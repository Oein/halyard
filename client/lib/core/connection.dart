// One encrypted connection to sailboat: WebSocket, Noise IK handshake, the
// chunked message framing, and request/response matching.
// Mirrors server/internal/secure/conn.go and server/internal/client.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'models.dart';
import 'noise.dart';

const protocolVersion = 1;
const _maxChunk = 60000;

/// Move expensive processing for large messages off the UI isolate.
const _bigMessage = 256 << 10;
const _flagFinal = 0;
const _flagMore = 1;

// Messages are JSON, with what is not text in them as base64: they deflate
// to a fraction, and a file's pieces back to about the size of the file.
// A side compresses a message when both said in the handshake that they
// read that ("deflate") and it comes out smaller: its last frame then
// carries this flag. Each message is compressed on its own.
const _flagDeflate = 2;

/// The least worth compressing: below it a message fits a packet anyway.
const _minDeflate = 128;

// Quick for a large message, which is mostly a file's piece and does not
// compress past its base64; thorough for the rest.
final _quick = ZLibCodec(raw: true, level: 1);
final _thorough = ZLibCodec(raw: true);

List<int> _deflate(List<int> msg) => (msg.length >= _bigMessage ? _quick : _thorough).encode(msg);

// Two messages are not JSON, when both said in the handshake that they
// know them ("terminalStream"; see server/internal/proto/terminal.go):
// terminal output as it is, and how much of it was taken here, which keeps
// the server from sending more than the link and the app keep up with. The
// first byte, which no JSON starts with, tells them apart.
const _msgTerminalData = 1;
const _msgTerminalAck = 2;

/// How much terminal output is taken before the server is told.
const _ackEvery = 32 << 10;

/// A terminal message: flags, the id's length, the id, the output.
TerminalData _decodeTerminalData(Uint8List msg) {
  final idEnd = 3 + msg[2];
  var data = idEnd;
  String? generation;
  int? offset;
  if (msg[1] & 2 != 0) {
    const uuidLength = 36;
    generation = ascii.decode(Uint8List.sublistView(msg, data, data + uuidLength));
    data += uuidLength;
    final cursor = ByteData.sublistView(msg, data, data + 8);
    // Dart web's ByteData does not implement getUint64.
    offset = cursor.getUint32(0) * 0x100000000 + cursor.getUint32(4);
    data += 8;
  }
  return TerminalData(
    sessionId: utf8.decode(Uint8List.sublistView(msg, 3, idEnd)),
    generation: generation,
    offset: offset,
    data: Uint8List.sublistView(msg, data),
    reset: msg[1] & 1 != 0,
    replay: msg[1] & 4 != 0,
  );
}

/// The message's JSON, or the [TerminalData] it is.
Object? _decodeMessage(List<int> msg) {
  try {
    if (msg[0] == _msgTerminalData) return _decodeTerminalData(msg is Uint8List ? msg : Uint8List.fromList(msg));
    return jsonDecode(utf8.decode(msg)) as Map<String, dynamic>;
  } catch (_) {
    return null;
  }
}

Object? _inflateAndDecode(List<int> msg) => _decodeMessage(_thorough.decode(msg));

/// [work] on [data] off the UI isolate, for a message large enough to
/// stall the app. Out here, where the closure takes nothing of a
/// connection along to the other isolate.
Future<T> _apart<T>(T Function(List<int>) work, List<int> data) =>
    onWeb ? Future.sync(() => work(data)) : Isolate.run(() => work(data));

/// In a browser: no isolates to move work to, and no zlib to compress
/// messages with, so none is asked for there.
const onWeb = bool.fromEnvironment('dart.library.js_interop');

class Push {
  Push(this.event, this.data);
  final String event;
  final dynamic data;
}

class HandshakeRejected implements Exception {
  HandshakeRejected(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

String wsUrl(String base) {
  var u = base.trim();
  while (u.endsWith('/')) {
    u = u.substring(0, u.length - 1);
  }
  if (u.startsWith('https://')) {
    u = 'wss://${u.substring(8)}';
  } else if (u.startsWith('http://')) {
    u = 'ws://${u.substring(7)}';
  } else if (!u.startsWith('ws')) {
    u = 'wss://$u';
  }
  return '$u/ws';
}

String newOperationId() {
  final rng = Random.secure();
  final bytes = List.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-'
      '${hex.substring(16, 20)}-${hex.substring(20)}';
}

class RclConnection {
  RclConnection._(this._ws, this._send, this._recv, this.welcome)
    : compressed = welcome['deflate'] == true,
      terminalStream = welcome['terminalStream'] == true;

  /// Whether the two sides agreed to compress messages.
  final bool compressed;

  /// Whether terminal output comes as messages of its own, not JSON.
  final bool terminalStream;

  /// Terminal output taken that the server is not yet told of.
  int _taken = 0;
  Timer? _ackTimer;

  final WebSocketChannel _ws;
  final CipherState _send;
  final CipherState _recv;
  final Map<String, dynamic> welcome;

  final _pushes = StreamController<Push>.broadcast();
  final _waiting = <int, Completer<dynamic>>{};
  final _done = Completer<void>();
  int _nextId = 0;
  Future<void> _sendChain = Future.value();
  final _partial = BytesBuilder(copy: false);
  Object? _closeError;

  /// When a frame last came from the server.
  DateTime get lastReceived => _lastReceived;
  DateTime _lastReceived = DateTime.now();

  Stream<Push> get pushes => _pushes.stream;
  Future<void> get done => _done.future;
  bool get isClosed => _done.isCompleted;

  /// Connects and completes the handshake. [pairCode] is only needed the
  /// first time a device connects.
  static Future<RclConnection> connect({
    required String baseUrl,
    required DhKeyPair key,
    required Uint8List serverKey,
    required String deviceName,
    String? pairCode,
    String app = 'remote-cl',
    bool separateStreams = false,
    String? parent,
    String? lane,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final ws = onWeb
        ? WebSocketChannel.connect(Uri.parse(wsUrl(baseUrl)))
        : IOWebSocketChannel.connect(
            Uri.parse(wsUrl(baseUrl)),
            // Also how long a pong may take: on a link that loses packets
            // TCP waits longer between its tries each time, and a link
            // ended for that is made again over the same link.
            pingInterval: const Duration(seconds: 60),
            connectTimeout: timeout,
          );
    try {
      await ws.ready.timeout(timeout);
    } catch (e) {
      unawaited(ws.sink.close());
      rethrow;
    }
    final frames = StreamIterator(ws.stream);
    try {
      final hs = NoiseInitiator(staticKey: key, remoteStatic: serverKey);
      final hello = utf8.encode(
        jsonEncode({
          'name': deviceName,
          if (pairCode != null && pairCode.isNotEmpty) 'pair': pairCode,
          'protocol': protocolVersion,
          'app': app,
          'deflate': !onWeb,
          'terminalStream': true,
          if (separateStreams) 'separateStreams': true,
          'parent': ?parent,
          'lane': ?lane,
        }),
      );
      ws.sink.add(await hs.writeMessage1(hello));
      if (!await frames.moveNext().timeout(timeout)) {
        throw const SocketException('Server closed the connection during the handshake');
      }
      final msg2 = frames.current;
      if (msg2 is! List<int>) throw const SocketException('Unexpected handshake reply');
      final Uint8List payload;
      final CipherState send, recv;
      try {
        (payload, send, recv) = await hs.readMessage2(msg2);
      } on NoiseException {
        throw HandshakeRejected('The server did not prove its identity. Is this the right server?');
      }
      final w = jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
      if (w['ok'] != true) {
        throw HandshakeRejected(w['error'] as String? ?? 'Connection refused');
      }
      if (lane != null && w['lane'] != lane) {
        throw const SocketException('Server did not negotiate the stream connection');
      }
      final c = RclConnection._(ws, send, recv, w);
      c._listen(frames);
      return c;
    } catch (e) {
      await frames.cancel();
      unawaited(ws.sink.close());
      rethrow;
    }
  }

  void _listen(StreamIterator<dynamic> frames) {
    () async {
      try {
        while (!isClosed && await frames.moveNext()) {
          final frame = frames.current;
          _lastReceived = DateTime.now();
          // Keep nonce order and let the stream pause between frames while
          // processing is in flight, including an isolate's work.
          if (!isClosed && frame is List<int>) await _onFrame(frame);
        }
      } catch (e) {
        _closeError = e;
      } finally {
        _finish();
        _partial.clear();
        try {
          await frames.cancel();
        } finally {
          await _ws.sink.close();
        }
      }
    }().ignore();
  }

  Future<void> _onFrame(List<int> frame) async {
    final plain = await _recv.decrypt(frame);
    if (isClosed || plain.isEmpty) return;
    _partial.add(Uint8List.sublistView(plain, 1));
    if (plain[0] == _flagMore) return;

    final msg = _partial.takeBytes();
    final Object? j;
    if (plain[0] == _flagDeflate && compressed) {
      if (msg.length >= _bigMessage) {
        j = await _apart(_inflateAndDecode, msg);
      } else {
        final inflated = _thorough.decode(msg);
        j = inflated.length >= _bigMessage && inflated[0] != _msgTerminalData
            ? await _apart(_decodeMessage, inflated)
            : _decodeMessage(inflated);
      }
    } else if (plain[0] == _flagFinal) {
      j = msg.length >= _bigMessage ? await _apart(_decodeMessage, msg) : _decodeMessage(msg);
    } else if (plain[0] == _flagDeflate) {
      throw const FormatException('a compressed message, which was not agreed on');
    } else {
      throw FormatException('unknown frame flag ${plain[0]}');
    }
    if (isClosed) return;
    if (j is TerminalData) {
      _pushes.add(Push('terminal.data', j));
      _taken += j.data.length;
      if (_taken >= _ackEvery) {
        _ackTerminal();
      } else if (_taken > 0) {
        _ackTimer ??= Timer(const Duration(milliseconds: 40), _ackTerminal);
      }
      return;
    }
    if (j is! Map<String, dynamic>) return;
    final event = j['event'];
    if (event is String) {
      _pushes.add(Push(event, j['data']));
      return;
    }
    final id = j['id'];
    final c = _waiting.remove(id);
    if (c == null) return;
    final err = j['error'];
    if (err is Map) {
      c.completeError(RpcException(err['code'] as String? ?? 'error', err['message'] as String? ?? 'error'));
    } else {
      c.complete(j['result']);
    }
  }

  void _ackTerminal() {
    _ackTimer?.cancel();
    _ackTimer = null;
    if (isClosed || _taken == 0) return;
    final ack = ByteData(5)
      ..setUint8(0, _msgTerminalAck)
      ..setUint32(1, _taken);
    _taken = 0;
    _sendMessage(ack.buffer.asUint8List()).ignore();
  }

  void _finish() {
    if (_done.isCompleted) return;
    _ackTimer?.cancel();
    final err = SocketException('Connection closed${_closeError != null ? ': $_closeError' : ''}');
    for (final c in _waiting.values) {
      c.completeError(err);
    }
    _waiting.clear();
    _pushes.close();
    _done.complete();
  }

  Future<void> _sendMessage(List<int> msg) {
    final next = _sendChain.then((_) async {
      if (isClosed) throw const SocketException('Not connected');
      var flagFinal = _flagFinal;
      if (compressed && msg.length >= _minDeflate) {
        final plain = msg;
        final z = plain.length >= _bigMessage ? await _apart(_deflate, plain) : _deflate(plain);
        if (z.length < plain.length) {
          msg = z;
          flagFinal = _flagDeflate;
        }
      }
      if (msg.length >= _bigMessage) {
        // Its frames encrypted together on another isolate, in order: the
        // chain keeps any other message from taking nonces between them.
        final frames = <Uint8List>[];
        for (var off = 0; off < msg.length || frames.isEmpty; off += _maxChunk) {
          final n = (msg.length - off).clamp(0, _maxChunk);
          final last = off + n >= msg.length;
          frames.add(
            Uint8List(n + 1)
              ..[0] = last ? flagFinal : _flagMore
              ..setRange(1, n + 1, msg, off),
          );
          if (last) break;
        }
        for (final ct in await _send.encryptAll(frames)) {
          _ws.sink.add(ct);
        }
        return;
      }
      var off = 0;
      while (true) {
        final n = (msg.length - off).clamp(0, _maxChunk);
        final last = off + n >= msg.length;
        final plain = Uint8List(n + 1)
          ..[0] = last ? flagFinal : _flagMore
          ..setRange(1, n + 1, msg, off);
        _ws.sink.add(await _send.encrypt(plain));
        off += n;
        if (last) return;
      }
    });
    _sendChain = next.catchError((_) {});
    return next;
  }

  /// Calls [method] and returns the decoded JSON result.
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) =>
      _call(method, params, timeout);

  Future<dynamic> callOperation(String id, String method, Object? params, Duration timeout) =>
      _call(method, params, timeout, operationId: id);

  Future<dynamic> _call(String method, Object? params, Duration timeout, {String? operationId}) async {
    if (isClosed) throw const SocketException('Not connected');
    final id = ++_nextId;
    final c = Completer<dynamic>();
    // The connection may go while the request is still being sent, before
    // anyone waits for the answer: that is told below, not as a stray error.
    c.future.ignore();
    _waiting[id] = c;
    final req = {'id': id, 'method': method, 'params': ?params, 'operationId': ?operationId};
    try {
      await _sendMessage(utf8.encode(jsonEncode(req)));
    } catch (_) {
      _waiting.remove(id);
      rethrow;
    }
    return c.future.timeout(
      timeout,
      onTimeout: () {
        _waiting.remove(id);
        throw TimeoutException('$method timed out');
      },
    );
  }

  Future<void> close() async {
    await _ws.sink.close();
    _finish();
  }
}

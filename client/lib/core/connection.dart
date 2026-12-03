// One encrypted connection to sailboat: WebSocket, Noise IK handshake, the
// chunked message framing, and request/response matching.
// Mirrors server/internal/secure/conn.go and server/internal/client.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';

import 'models.dart';
import 'noise.dart';

const protocolVersion = 1;
const _maxChunk = 60000;

/// Messages this long are encrypted off the UI isolate.
const _bigMessage = 256 << 10;
const _flagFinal = 0;
const _flagMore = 1;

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

class RclConnection {
  RclConnection._(this._ws, this._send, this._recv, this.welcome);

  final IOWebSocketChannel _ws;
  final CipherState _send;
  final CipherState _recv;
  final Map<String, dynamic> welcome;

  final _pushes = StreamController<Push>.broadcast();
  final _waiting = <int, Completer<dynamic>>{};
  final _done = Completer<void>();
  int _nextId = 0;
  Future<void> _sendChain = Future.value();
  Future<void> _recvChain = Future.value();
  final _partial = BytesBuilder(copy: false);
  Object? _closeError;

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
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final ws = IOWebSocketChannel.connect(
      Uri.parse(wsUrl(baseUrl)),
      pingInterval: const Duration(seconds: 20),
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
        while (await frames.moveNext()) {
          final f = frames.current;
          if (f is List<int>) {
            // Decryption is asynchronous, but nonces must be used in order.
            _recvChain = _recvChain.then((_) => _onFrame(f));
          }
        }
      } catch (e) {
        _closeError = e;
      }
      await _recvChain.catchError((_) {});
      _finish();
    }();
  }

  Future<void> _onFrame(List<int> frame) async {
    if (isClosed) return;
    final Uint8List plain;
    try {
      plain = await _recv.decrypt(frame);
    } catch (e) {
      _closeError = e;
      await close();
      return;
    }
    if (plain.isEmpty) return;
    _partial.add(plain.sublist(1));
    if (plain[0] != _flagFinal) return;
    final msg = _partial.takeBytes();
    final Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(msg)) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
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

  void _finish() {
    if (_done.isCompleted) return;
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
      if (msg.length >= _bigMessage) {
        // Its frames encrypted together on another isolate, in order: the
        // chain keeps any other message from taking nonces between them.
        final frames = <Uint8List>[];
        for (var off = 0; off < msg.length || frames.isEmpty; off += _maxChunk) {
          final n = (msg.length - off).clamp(0, _maxChunk);
          final last = off + n >= msg.length;
          frames.add(
            Uint8List(n + 1)
              ..[0] = last ? _flagFinal : _flagMore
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
          ..[0] = last ? _flagFinal : _flagMore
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
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (isClosed) throw const SocketException('Not connected');
    final id = ++_nextId;
    final c = Completer<dynamic>();
    _waiting[id] = c;
    final req = {'id': id, 'method': method, if (params != null) 'params': params};
    await _sendMessage(utf8.encode(jsonEncode(req)));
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

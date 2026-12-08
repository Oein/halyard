// Transfers and a connection that goes: a download or an upload waits for
// it and goes on where it was; what a download had got to is kept on disk
// for the next time when it could not wait any longer.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/download_parts.dart';
import 'package:remote_cl/platform/downloads.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/session_controller.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, this.fn)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      ) {
    status = LinkStatus.connected;
  }
  FutureOr<dynamic> Function(String method, Map params) fn;

  /// How often the connection was asked for at once.
  int woken = 0;

  @override
  void wake() => woken++;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      fn(method, params as Map);

  void up(bool on) {
    status = on ? LinkStatus.connected : LinkStatus.offline;
    notifyListeners();
  }
}

const _piece = 1000;

/// A server with one file, read in pieces of [_piece] bytes.
Map _read(Uint8List file, Map p, {int? modTime = 1700000000000}) {
  final off = p['offset'] as int;
  if (off > file.length) throw RpcException('error', 'offset is outside the file');
  final end = off + _piece < file.length ? off + _piece : file.length;
  return {'size': file.length, 'data': base64Encode(Uint8List.sublistView(file, off, end)), 'modTime': ?modTime};
}

Uint8List _bytes(int n, [int salt = 0]) => Uint8List.fromList(List.generate(n, (i) => (i + salt) % 251));

void main() {
  late DhKeyPair key;
  late Directory dir;
  final realFolder = DownloadPart.folder;
  setUpAll(() async => key = await DhKeyPair.generate());
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('parts_test');
    DownloadPart.folder = () async => Directory('${dir.path}/parts');
  });
  tearDown(() async {
    DownloadPart.folder = realFolder;
    await dir.delete(recursive: true);
  });
  Future<List<String>> kept() async {
    final parts = Directory('${dir.path}/parts');
    return [if (await parts.exists()) ...parts.listSync().map((f) => f.uri.pathSegments.last)];
  }

  test('a download waits for a connection that went, and goes on from the same byte', () async {
    final file = _bytes(_piece * 3 + 5);
    final asked = <int>[];
    late _Conn conn;
    var broken = false;
    conn = _Conn(key, (method, p) {
      asked.add(p['offset'] as int);
      if (asked.length == 2) {
        // Wi-Fi gone under the second piece.
        broken = true;
        conn.up(false);
        throw const SocketException('Connection closed');
      }
      return _read(file, p);
    });
    addTearDown(conn.dispose);
    final seen = <TransferProgress>[];
    final run = conn.readFile('/p/a.bin', progress: seen.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(broken, isTrue);
    expect(asked, [0, _piece], reason: 'nothing is asked for while there is no connection');
    expect(conn.woken, 1, reason: 'the connection is asked for at once, not at its next try');
    expect(seen.last.waiting, isTrue);
    expect(seen.last.done, _piece);
    expect(seen.last.label, '1000 B / 2.9 KB · 연결을 기다리는 중');

    conn.up(true);
    expect(await run, file);
    expect(asked, [0, _piece, _piece, _piece * 2, _piece * 3]);
    expect(seen.last.waiting, isFalse);
    expect(seen.last.fraction, 1);
  });

  test('a download that cannot wait any longer leaves its part, and the next one goes on from it', () async {
    final file = _bytes(_piece * 3 + 5);
    final asked = <int>[];
    var up = false;
    late _Conn conn;
    conn = _Conn(key, (method, p) {
      asked.add(p['offset'] as int);
      if (!up && asked.length == 3) {
        conn.up(false);
        throw const SocketException('Connection closed');
      }
      return _read(file, p);
    });
    addTearDown(conn.dispose);
    conn.transferPatience = Duration.zero;
    await expectLater(conn.download('/p/a.bin'), throwsA(isA<SocketException>()));
    final left = await kept();
    expect(left, hasLength(1));
    expect(left.single, endsWith('.${file.length}.1700000000000.part'));
    expect(File('${dir.path}/parts/${left.single}').lengthSync(), _piece * 2);

    // Later, the connection back (or the app started again): from there.
    up = true;
    conn.up(true);
    asked.clear();
    final seen = <TransferProgress>[];
    final got = await conn.download('/p/a.bin', progress: seen.add);
    expect(asked, [_piece * 2, _piece * 3]);
    expect(seen.first.done, _piece * 3, reason: 'the bar starts where the last download stopped');
    expect(got.length, file.length);
    expect(await got.read(), file);

    // The file is the caller's now: moved into Downloads, nothing is left.
    final moved = await Downloads.moveInto(Directory('${dir.path}/Downloads'), 'a.bin', got.file!);
    expect(moved.path, '${dir.path}/Downloads/a.bin');
    expect(await moved.readAsBytes(), file);
    expect(await kept(), isEmpty);
    final other = File('${dir.path}/again')..writeAsBytesSync([1, 2, 3]);
    expect((await Downloads.moveInto(Directory('${dir.path}/Downloads'), 'a.bin', other)).path, endsWith('a (1).bin'));
  });

  test('a part is not continued with pieces of a file that has changed since', () async {
    var file = _bytes(_piece * 3);
    var modTime = 1;
    final asked = <int>[];
    var fail = true;
    late _Conn conn;
    conn = _Conn(key, (method, p) {
      asked.add(p['offset'] as int);
      if (fail && asked.length == 2) {
        conn.up(false);
        throw const SocketException('Connection closed');
      }
      return _read(file, p, modTime: modTime);
    });
    addTearDown(conn.dispose);
    conn.transferPatience = Duration.zero;
    await expectLater(conn.download('/p/a.bin'), throwsA(isA<SocketException>()));
    expect(await kept(), hasLength(1));

    // The same size, written again in the meantime.
    file = _bytes(_piece * 3, 7);
    modTime = 2;
    fail = false;
    conn.up(true);
    asked.clear();
    var got = await conn.download('/p/a.bin');
    expect(asked, [_piece, 0, _piece, _piece * 2], reason: 'starts over once it sees the file is another');
    expect(await got.read(), file);
    await got.discard();
    expect(await kept(), isEmpty);

    // Shorter than the part now: the server refuses the offset.
    fail = true;
    asked.clear();
    conn.up(true);
    await expectLater(conn.download('/p/a.bin'), throwsA(isA<SocketException>()));
    expect(await kept(), hasLength(1));
    file = _bytes(10);
    modTime = 3;
    fail = false;
    conn.up(true);
    got = await conn.download('/p/a.bin');
    expect(await got.read(), file);
    await got.discard();

    // Changed while a download waited for its connection: the same.
    file = _bytes(_piece * 3);
    asked.clear();
    conn.transferPatience = const Duration(minutes: 3);
    conn.fn = (method, p) {
      asked.add(p['offset'] as int);
      if (asked.length == 3) {
        conn.up(false);
        file = _bytes(_piece * 2 + 1, 9);
        modTime = 4;
        scheduleMicrotask(() => conn.up(true));
        throw const SocketException('Connection closed');
      }
      return _read(file, p, modTime: modTime);
    };
    expect(await conn.readFile('/p/a.bin'), file);
    expect(asked, [0, _piece, _piece * 2, _piece * 2, 0, _piece, _piece * 2]);
  });

  test('parts are not left where they could not be gone on with', () async {
    final file = _bytes(_piece * 3);
    var n = 0;
    late _Conn conn;
    // A server from before it told when a file changed: the part could be
    // of any file of that size the next time.
    conn = _Conn(key, (method, p) {
      if (++n == 2) {
        conn.up(false);
        throw const SocketException('Connection closed');
      }
      return _read(file, p, modTime: null);
    });
    addTearDown(conn.dispose);
    conn.transferPatience = Duration.zero;
    await expectLater(conn.download('/p/a.bin'), throwsA(isA<SocketException>()));
    expect(await kept(), isEmpty);

    // The file is gone from the server.
    conn.up(true);
    n = 0;
    conn.fn = (method, p) => ++n == 2 ? throw RpcException('error', 'no such file') : _read(file, p);
    await expectLater(conn.download('/p/a.bin'), throwsA(isA<RpcException>()));
    expect(await kept(), isEmpty);

    // The same file is not downloaded twice at once into one part.
    final gate = Completer<void>();
    conn.fn = (method, p) async {
      await gate.future;
      return _read(file, p);
    };
    final first = conn.download('/p/a.bin');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await expectLater(conn.download('/p/a.bin'), throwsStateError);
    gate.complete();
    await (await first).discard();

    // Parts no one came back for go after a few days; newer ones stay.
    final parts = Directory('${dir.path}/parts');
    final old = File('${parts.path}/00aa.10.5.part')..writeAsBytesSync([1]);
    old.setLastModifiedSync(DateTime.now().subtract(DownloadPart.keptFor + const Duration(hours: 1)));
    File('${parts.path}/00bb.10.5.part').writeAsBytesSync([1]);
    File('${parts.path}/stray.tmp').writeAsBytesSync([1]);
    await DownloadPart.sweep();
    expect(await kept(), ['00bb.10.5.part']);
  });

  test('an upload sends the piece again when its connection went, and goes on', () async {
    final data = _bytes(transferPiece * 2 + 5);
    final stored = BytesBuilder();
    final asked = <int>[];
    late _Conn conn;
    conn = _Conn(key, (method, p) {
      expect(method, 'fs.write');
      asked.add(p['offset'] as int);
      if (asked.length == 2) {
        conn.up(false);
        scheduleMicrotask(() => conn.up(true));
        throw const SocketException('Connection closed');
      }
      expect(p['offset'], stored.length);
      stored.add(base64Decode(p['data'] as String));
      return {'path': p['path'], 'size': stored.length};
    });
    addTearDown(conn.dispose);
    final seen = <TransferProgress>[];
    await conn.writeFile('/p/a.bin', UploadSource.bytes('a.bin', data), progress: seen.add);
    expect(asked, [0, transferPiece, transferPiece, transferPiece * 2]);
    expect(stored.toBytes(), data);
    expect(seen.where((at) => at.waiting), hasLength(1));
    expect(seen.last.fraction, 1);
  });

  test('an upload starts over once when an older server will not take a piece twice', () async {
    final data = _bytes(transferPiece + 5);
    final stored = BytesBuilder();
    final asked = <int>[];
    var lost = false;
    late _Conn conn;
    conn = _Conn(key, (method, p) {
      final off = p['offset'] as int;
      asked.add(off);
      if (off == 0) stored.clear();
      if (off != stored.length)
        throw RpcException('error', 'upload is at ${stored.length} bytes, not $off; start again');
      stored.add(base64Decode(p['data'] as String));
      if (!lost) {
        // The piece arrived; its answer did not.
        lost = true;
        conn.up(false);
        scheduleMicrotask(() => conn.up(true));
        throw const SocketException('Connection closed');
      }
      return {'path': p['path'], 'size': stored.length};
    });
    addTearDown(conn.dispose);
    await conn.writeFile('/p/a.bin', UploadSource.bytes('a.bin', data));
    expect(asked, [0, 0, transferPiece]);
    expect(stored.toBytes(), data);

    // What the server says of a piece sent once is the upload's answer.
    conn.fn = (method, p) => throw RpcException('conflict', 'exists');
    await expectLater(
      conn.writeFile('/p/a.bin', UploadSource.bytes('a.bin', data)),
      throwsA(isA<RpcException>().having((e) => e.code, 'code', 'conflict')),
    );
  });

  test('a file attached to a chat goes up across a break, and can be cancelled while it waits', () async {
    final data = _bytes(transferPiece + 5);
    final stored = BytesBuilder();
    var n = 0;
    late _Conn conn;
    conn = _Conn(key, (method, p) {
      expect(method, 'upload.put');
      if (++n == 2) {
        conn.up(false);
        scheduleMicrotask(() => conn.up(true));
        throw const SocketException('Connection closed');
      }
      expect(p['offset'] ?? 0, stored.length);
      expect(p['id'], stored.length == 0 ? isNull : 'up-1');
      stored.add(base64Decode(p['data'] as String));
      return {'id': 'up-1'};
    });
    addTearDown(conn.dispose);
    final ctl = conn.controller('s');
    expect(await ctl.upload(UploadSource.bytes('a.bin', data)), 'up-1');
    expect(stored.toBytes(), data);

    // No connection, and none coming: cancelling ends the wait.
    conn.up(false);
    conn.fn = (method, p) => throw const SocketException('Not connected');
    var cancelled = false;
    final run = ctl.upload(UploadSource.bytes('b.bin', data), cancelled: () => cancelled);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    cancelled = true;
    await expectLater(run.timeout(const Duration(seconds: 5)), throwsA(isA<UploadCancelled>()));
  });

  test('a transfer gives up on a connection that breaks under the same piece every time', () async {
    var n = 0;
    final conn = _Conn(key, (method, p) {
      n++;
      throw TimeoutException('fs.read timed out');
    });
    addTearDown(conn.dispose);
    await expectLater(conn.readFile('/p/a.bin'), throwsA(isA<TimeoutException>()));
    expect(n, 8);
  });
}

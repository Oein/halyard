// Talks to the Sailboat server over the Noise protocol. Needs a sailboat binary:
//   SAILBOAT_BIN=/path/to/sailboat flutter test test/interop_test.dart
// Skipped when neither SAILBOAT_BIN nor RCLD_BIN is set.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/connection.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/state/port_forward.dart';

void main() {
  final bin = Platform.environment['SAILBOAT_BIN'] ?? Platform.environment['RCLD_BIN'];
  final skip = bin == null ? 'set SAILBOAT_BIN to a sailboat binary to run' : null;
  late Directory dir;
  late Process server;
  late Map<String, String> env;
  late String url;

  setUpAll(() async {
    if (bin == null) return;
    dir = await Directory.systemTemp.createTemp('rcl-interop');
    final port = 20000 + Random().nextInt(20000);
    url = 'http://127.0.0.1:$port';
    env = {'RCLD_CONFIG_DIR': '${dir.path}/cfg', 'RCLD_DATA_DIR': '${dir.path}/data'};
    await Directory('${dir.path}/cfg').create();
    await File('${dir.path}/cfg/config.json').writeAsString(
      jsonEncode({
        'listenAddr': '127.0.0.1:$port',
        'tunnel': {'mode': 'none'},
        // No session is started here, so claude itself is never needed.
        'claudePath': '/bin/true',
        'projectsDir': '${dir.path}/projects',
      }),
    );
    server = await Process.start(bin, ['serve'], environment: env);
    server.stdout.drain<void>();
    server.stderr.drain<void>();
    for (var i = 0; i < 50; i++) {
      try {
        final r = await HttpClient().getUrl(Uri.parse('$url/healthz')).then((r) => r.close());
        if (r.statusCode == 200) break;
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  });

  tearDownAll(() async {
    if (bin == null) return;
    server.kill();
    await server.exitCode;
    await dir.delete(recursive: true);
  });

  Future<PairLink> pairLink() async {
    final r = await Process.run(bin!, ['pair'], environment: env);
    final line = (r.stdout as String).split('\n').firstWhere((l) => l.startsWith('rcl://'));
    return PairLink.parse(line);
  }

  test('pairs, calls, and reconnects with the paired key', skip: skip, () async {
    final link = await pairLink();
    expect(link.url, url);
    final key = await DhKeyPair.generate();
    var c = await RclConnection.connect(
      baseUrl: link.url,
      key: key,
      serverKey: link.serverKey,
      deviceName: 'dart test',
      pairCode: link.code,
    );
    final info = ServerInfo.fromJson(await c.call('server.info') as Map<String, dynamic>);
    expect(info.protocolVersion, protocolVersion);
    expect(info.deviceId, c.welcome['deviceId']);

    final projDir = '${dir.path}/proj';
    final p = Project.fromJson(await c.call('project.add', {'path': projDir, 'create': true}) as Map<String, dynamic>);
    expect(p.path, endsWith('proj'));
    final listing = FsListing.fromJson(await c.call('fs.list', {'path': dir.path}) as Map<String, dynamic>);
    expect(listing.entries.map((e) => e.name), contains('proj'));

    // Errors come back as RpcException.
    await expectLater(c.call('session.get', {'id': 'nope'}), throwsA(isA<RpcException>()));
    await c.close();

    // Reconnect without a code.
    c = await RclConnection.connect(baseUrl: link.url, key: key, serverKey: link.serverKey, deviceName: 'dart test');
    final projects = await c.call('project.list') as List;
    expect(projects, hasLength(1));
    await c.close();
  });

  test('large compressed messages and concurrent replies are decoded intact', skip: skip, () async {
    final link = await pairLink();
    final key = await DhKeyPair.generate();
    final c = await RclConnection.connect(
      baseUrl: link.url,
      key: key,
      serverKey: link.serverKey,
      deviceName: 'big',
      pairCode: link.code,
    );
    // A highly compressible 300 KB request and response, alongside a
    // small RPC on the same connection.
    final big = 'x' * 300000;
    await expectLater(
      c.call('session.rename', {'id': big, 'title': 'y'}),
      throwsA(isA<RpcException>().having((e) => e.code, 'code', 'not_found')),
    );
    final path = '${dir.path}/large.txt';
    await File(path).writeAsString(big);
    final (read, projects) = await (
      c.call('fs.read', {'path': path, 'offset': 0, 'limit': big.length}),
      c.call('project.list'),
    ).wait;
    expect(base64Decode((read as Map)['data'] as String), utf8.encode(big));
    expect(projects, isA<List>());
    await c.close();
  });

  test('messages are compressed, and a file goes up and down across pieces sent twice', skip: skip, () async {
    final link = await pairLink();
    final c = await RclConnection.connect(
      baseUrl: link.url,
      key: await DhKeyPair.generate(),
      serverKey: link.serverKey,
      deviceName: 'files',
      pairCode: link.code,
    );
    expect(c.compressed, isTrue, reason: 'this server reads compressed messages');
    final path = '${dir.path}/up.bin';
    // Text, which compresses, then bytes that do not: both arrive as sent.
    final rnd = Random(7);
    final data = Uint8List.fromList([
      ...utf8.encode('the same line again and again\n' * 20000),
      for (var i = 0; i < 700000; i++) rnd.nextInt(256),
    ]);
    const piece = 400000;
    Future<void> put(int off) => c.call('fs.write', {
      'path': path,
      'data': base64Encode(Uint8List.sublistView(data, off, min(off + piece, data.length))),
      'offset': off,
      'done': off + piece >= data.length,
    });
    // Each piece twice, as when its answer is lost with the connection and
    // it is sent again: the last one too, which has made the file by then.
    for (var off = 0; off < data.length; off += piece) {
      await put(off);
      await put(off);
    }
    expect(await File(path).readAsBytes(), data);
    expect(dir.listSync().map((f) => f.path.split('/').last), isNot(contains(startsWith('.up.bin'))));

    final back = BytesBuilder();
    int? modTime;
    while (back.length < data.length) {
      final r = await c.call('fs.read', {'path': path, 'offset': back.length, 'limit': 300000}) as Map;
      expect(r['size'], data.length);
      // What a download that goes on later knows the file by.
      modTime ??= r['modTime'] as int;
      expect(r['modTime'], modTime);
      final got = base64Decode(r['data'] as String);
      expect(got.length, lessThanOrEqualTo(300000));
      back.add(got);
    }
    expect(back.toBytes(), data);
    expect(DateTime.now().millisecondsSinceEpoch - modTime!, inInclusiveRange(0, 60000));
    await c.close();
  });

  // Also with a server from before terminal messages, which sends JSON.
  test('terminal output arrives whole and in order, past what may go untaken', skip: skip, () async {
    final link = await pairLink();
    final c = await RclConnection.connect(
      baseUrl: link.url,
      key: await DhKeyPair.generate(),
      serverKey: link.serverKey,
      deviceName: 'terminal',
      pairCode: link.code,
    );
    final shell = await c.call('shell.open', {'cwd': dir.path}) as Map;
    final id = 'shell:${shell['id']}';
    final text = StringBuffer();
    final done = Completer<void>();
    var resets = 0, tail = '';
    final sub = c.pushes.listen((p) {
      if (p.event != 'terminal.data') return;
      expect(p.data, c.terminalStream ? isA<TerminalData>() : isA<Map<String, dynamic>>());
      final d = p.data is TerminalData ? p.data as TerminalData : TerminalData.fromJson(p.data as Map<String, dynamic>);
      expect(d.sessionId, id);
      if (d.reset) resets++;
      final t = utf8.decode(d.data);
      text.write(t);
      tail += t;
      if (tail.contains('end-42\r') && !done.isCompleted) done.complete();
      tail = tail.substring(max(0, tail.length - 10));
    });
    await c.call('terminal.attach', {'id': id, 'cols': 200, 'rows': 40});
    // About 1.2 MB, slower than it is read: more than the server sends
    // ahead of what is taken, none of it skipped. An older server cuts off
    // a client it is too fast for, and gets less to say.
    final count = c.terminalStream ? 5000 : 200;
    final script =
        'i=0; while [ \$i -lt 12 ]; do seq -f "\$i-%05g-0123456789" $count; i=\$((i+1)); sleep 0.1; done; '
        'echo end-\$((40+2))';
    await c.call('terminal.input', {'id': id, 'data': base64Encode(utf8.encode('$script\r'))});
    await done.future.timeout(const Duration(seconds: 30));
    expect(resets, 1);
    final lines = RegExp(r'\d+-\d{5}-0123456789$', multiLine: true);
    expect(
      [for (final m in lines.allMatches(text.toString().replaceAll('\r', ''))) m[0]],
      [for (var i = 0; i < 12; i++) for (var n = 1; n <= count; n++) '$i-${'$n'.padLeft(5, '0')}-0123456789'],
    );
    await c.call('shell.close', {'id': shell['id']});
    await sub.cancel();
    await c.close();
  });

  test('unpaired keys and wrong server keys are refused', skip: skip, () async {
    final link = await pairLink();
    final key = await DhKeyPair.generate();
    await expectLater(
      RclConnection.connect(baseUrl: link.url, key: key, serverKey: link.serverKey, deviceName: 'x'),
      throwsA(isA<HandshakeRejected>()),
    );
    final wrong = Uint8List.fromList((await DhKeyPair.generate()).publicKey);
    await expectLater(
      RclConnection.connect(baseUrl: link.url, key: key, serverKey: wrong, deviceName: 'x', pairCode: link.code),
      throwsA(anything),
    );
  });

  test('a forwarded port reaches a server next to sailboat', skip: skip, () async {
    final link = await pairLink();
    final c = await RclConnection.connect(
      baseUrl: link.url,
      key: await DhKeyPair.generate(),
      serverKey: link.serverKey,
      deviceName: 'ports',
      pairCode: link.code,
    );
    final body = 'y' * (1 << 20);
    final dev = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dev.listen(
      (r) => r.response
        ..write(body)
        ..close(),
    );
    final listed = await c.call('port.list') as List;
    expect(listed.map((p) => (p as Map)['port']), contains(dev.port));

    final fw = PortForwarder((m, [p]) => c.call(m, p));
    final sub = c.pushes.listen((p) {
      final d = p.data as Map;
      if (p.event == 'port.data') fw.onData(d['stream'] as String, base64Decode(d['data'] as String));
      if (p.event == 'port.closed') fw.onClosed(d['stream'] as String);
    });
    final local = await fw.forward(dev.port);
    final s = await Socket.connect(InternetAddress.loopbackIPv4, local);
    s.write('GET / HTTP/1.0\r\n\r\n');
    final reply = await utf8.decoder.bind(s).join();
    expect(reply, startsWith('HTTP/1.0 200'));
    expect(reply, endsWith(body));
    await sub.cancel();
    fw.dispose();
    await dev.close(force: true);
    await c.close();
  });
}

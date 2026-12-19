// Reaching a server by its own network and by its tunnel (lib/core/dial.dart).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/connection.dart';
import 'package:remote_cl/core/dial.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';

const _tunnel = 'https://x.trycloudflare.com';
const _lan = '192.168.0.5:7878';
const _lanUrl = 'http://192.168.0.5:7878';

/// Dials by a script: for each URL, how long it takes and whether it works.
class _Net {
  _Net(this.script);
  final Map<String, (Duration, Object?)> script; // error, or null to work
  final dialed = <String>[];
  final closed = <String>[];

  Future<String> dial(String url, Duration timeout) async {
    dialed.add(url);
    final (after, error) = script[url] ?? (const Duration(hours: 1), null);
    await Future<void>.delayed(after);
    if (error != null) throw error;
    return url;
  }

  void close(String c) => closed.add(c);
}

Future<Dialed<String>> _run(_Net n, {List<String> direct = const [_lan], Duration head = const Duration(milliseconds: 100)}) =>
    dialBoth<String>(tunnelUrl: _tunnel, direct: direct, dial: n.dial, close: n.close, headStart: head);

void main() {
  Duration ms(int n) => Duration(milliseconds: n);

  test('the LAN wins when it answers within the head start, and the tunnel is never dialed', () async {
    final n = _Net({_lanUrl: (ms(20), null), _tunnel: (ms(20), null)});
    final d = await _run(n);
    expect(d.route, LinkRoute.lan);
    expect(d.conn, _lanUrl);
    await Future<void>.delayed(ms(200));
    expect(n.dialed, [_lanUrl]);
    expect(n.closed, isEmpty);
  });

  test('a dead LAN (nothing answers) falls back to the tunnel within a second', () async {
    final n = _Net({_tunnel: (ms(30), null)}); // the LAN address never answers
    final w = Stopwatch()..start();
    final d = await _run(n);
    expect(d.route, LinkRoute.tunnel);
    expect(w.elapsed, lessThan(const Duration(seconds: 1)));
    expect(w.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 100))); // after the head start
  });

  test('a LAN that refuses at once does not delay the tunnel at all', () async {
    final n = _Net({_lanUrl: (ms(1), const SocketException('refused')), _tunnel: (ms(10), null)});
    final w = Stopwatch()..start();
    final d = await _run(n, head: const Duration(seconds: 5));
    expect(d.route, LinkRoute.tunnel);
    expect(w.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('away from home the LAN failure is not the error: the tunnel fails with its own', () async {
    final n = _Net({_lanUrl: (ms(1), const SocketException('no route')), _tunnel: (ms(5), TimeoutException('tunnel down'))});
    await expectLater(_run(n), throwsA(isA<TimeoutException>().having((e) => e.message, 'message', 'tunnel down')));
  });

  test('a tunnel that rejects the device still says so, whatever the LAN did', () async {
    final n = _Net({_lanUrl: (ms(1), HandshakeRejected('the server did not prove its identity')), _tunnel: (ms(5), HandshakeRejected('device revoked'))});
    await expectLater(_run(n), throwsA(isA<HandshakeRejected>().having((e) => e.reason, 'reason', 'device revoked')));
  });

  test('the first to complete wins; the other is closed when it completes', () async {
    // The LAN is slow (past the head start); the tunnel answers first.
    final n = _Net({_lanUrl: (ms(250), null), _tunnel: (ms(20), null)});
    final d = await _run(n);
    expect(d.route, LinkRoute.tunnel);
    expect(n.closed, isEmpty); // the loser is still on its way
    await Future<void>.delayed(ms(400));
    expect(n.closed, [_lanUrl]);
  });

  test('a LAN that completes after the tunnel has started still wins if first', () async {
    final n = _Net({_lanUrl: (ms(150), null), _tunnel: (ms(300), null)});
    final d = await _run(n);
    expect(d.route, LinkRoute.lan);
    await Future<void>.delayed(ms(400));
    expect(n.closed, [_tunnel]);
  });

  test('without direct addresses it is the tunnel alone, started at once', () async {
    final n = _Net({_tunnel: (ms(1), null)});
    final d = await _run(n, direct: const [], head: const Duration(seconds: 5));
    expect(d.route, LinkRoute.tunnel);
    expect(n.dialed, [_tunnel]);
  });

  test('a stranger on the LAN address fails the handshake, and the tunnel is used', () async {
    // Another server at the address the profile remembers: it does not hold
    // the key, so it answers a handshake with noise.
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    var hellos = 0;
    http.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((m) {
        hellos++;
        ws.add(Uint8List.fromList(List.generate(80, (i) => Random().nextInt(256))));
      });
    });
    final key = await DhKeyPair.generate();
    final serverKey = (await DhKeyPair.generate()).publicKey;
    Object? lanFailure;
    final d = await dialBoth<String>(
      tunnelUrl: _tunnel,
      direct: ['127.0.0.1:${http.port}'],
      headStart: const Duration(milliseconds: 500),
      dial: (url, timeout) async {
        if (url == _tunnel) return 'tunnel';
        try {
          await RclConnection.connect(
            baseUrl: url,
            key: key,
            serverKey: serverKey,
            deviceName: 't',
            pairCode: 'PAIRCODE',
            timeout: timeout,
          );
        } catch (e) {
          lanFailure = e;
          rethrow;
        }
        return 'lan';
      },
      close: (_) {},
    );
    expect(d.route, LinkRoute.tunnel);
    expect(lanFailure, isA<HandshakeRejected>().having((e) => e.reason, 'reason', contains('right server')));
    // The only thing it was sent was the handshake's first message, whose
    // payload (the pairing code) is encrypted to the server's key.
    expect(hellos, 1);
  });

  group('what is remembered', () {
    test('a profile saved before direct addresses loads, and one without them saves as before', () {
      final old = {
        'serverId': 'abc',
        'name': 'box',
        'url': _tunnel,
        'serverKey': base64Encode(List.filled(32, 1)),
        'paired': true,
      };
      final p = ServerProfile.fromJson(old);
      expect(p.direct, isEmpty);
      expect(p.toJson().containsKey('direct'), isFalse);
      p.direct = [_lan];
      final back = ServerProfile.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(back.direct, [_lan]);
      // An older app reads the same JSON: it only ever looks at the keys it knows.
      expect(back.toJson()['url'], _tunnel);
    });

    test('a pairing link carries them, and an old link has none', () {
      final k = base64Url.encode(List.filled(32, 7)).replaceAll('=', '');
      final withLan = PairLink.parse('rcl://pair?u=${Uri.encodeComponent(_tunnel)}&k=$k&c=ABC&id=sid&l=${Uri.encodeComponent('$_lan,100.64.0.3:7878')}');
      expect(withLan.url, _tunnel);
      expect(withLan.direct, [_lan, '100.64.0.3:7878']);
      expect(PairLink.parse('rcl://pair?u=${Uri.encodeComponent(_tunnel)}&k=$k&c=ABC&id=sid').direct, isEmpty);
    });

    test('server.info says [] for none, and nothing for a guest or an older server', () {
      Map<String, dynamic> info(Map<String, dynamic> extra) => {'version': 'v', 'protocolVersion': 1, 'hostname': 'h', ...extra};
      expect(ServerInfo.fromJson(info({'direct': [_lan]})).direct, [_lan]);
      expect(ServerInfo.fromJson(info({'direct': <String>[]})).direct, isEmpty);
      expect(ServerInfo.fromJson(info({'direct': null})).direct, isNull);
      expect(ServerInfo.fromJson(info({})).direct, isNull);
    });
  });
}

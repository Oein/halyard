// The address a router's port forward gives the server: told apart from the
// network's own, shown as the one that won, and kept in the config.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/dial.dart';
import 'package:remote_cl/state/local_server.dart';

void main() {
  test('an address on the server\'s own network is told from one reached from outside', () {
    for (final a in [
      '192.168.0.5:7878',
      'http://10.1.2.3:7878',
      '172.16.0.1:1',
      '172.31.255.255:1',
      '100.64.0.3:7878',
      '100.127.1.1:7878',
      '169.254.1.1:7878',
      '127.0.0.1:7878',
      '[fd12:3456::1]:7878',
      '[fe80::1]:7878',
      '[::1]:7878',
      'nas:7878',
      'mac.local:7878',
      'server.lan:7878',
    ]) {
      expect(isSameNetwork(a), isTrue, reason: a);
      expect(routeLabel(LinkRoute.lan, directUrl(a)), '같은 네트워크로 직접', reason: a);
    }
    for (final a in [
      'my.example.org:7878',
      'https://my.example.org:7878',
      '203.0.113.7:8443',
      '172.32.0.1:1',
      '172.15.0.1:1',
      '100.128.0.1:7878',
      '100.63.0.1:7878',
      '[2001:db8::1]:7878',
      '192.169.0.1:1',
    ]) {
      expect(isSameNetwork(a), isFalse, reason: a);
      expect(routeLabel(LinkRoute.lan, directUrl(a)), '직접 연결', reason: a);
    }
    expect(routeLabel(LinkRoute.tunnel, 'https://x.trycloudflare.com'), 'Cloudflare 터널');
  });

  test('what settings shows is the address that won, not the whole list', () {
    final direct = ['192.168.0.5:7878', 'my.example.org:7878'];
    expect(hostPort(directUrl(direct[1])), 'my.example.org:7878');
    expect(hostPort('http://192.168.0.5:7878/'), '192.168.0.5:7878');
    expect(hostPort('https://x.trycloudflare.com'), 'x.trycloudflare.com');
  });

  test('an external address is read as sailboat reads it', () {
    expect(LocalServer.parseExternal(' My.Example.org:7878 '), 'my.example.org:7878');
    expect(LocalServer.parseExternal('203.0.113.7:8443'), '203.0.113.7:8443');
    expect(LocalServer.parseExternal('[2001:db8::1]:7878'), '[2001:db8::1]:7878');
    for (final s in [
      '',
      'my.example.org',
      'my.example.org:',
      'my.example.org:0',
      'my.example.org:65536',
      'my.example.org:07878',
      'http://my.example.org:7878',
      'my.example.org:7878/x',
      'me@my.example.org:7878',
      '2001:db8::1:7878',
      '127.0.0.1:7878',
      '0.0.0.0:7878',
      '999.1.1.1:7878',
      '-a.example.org:1',
      'a..b:1',
      'ex_ample.org:1',
    ]) {
      expect(LocalServer.parseExternal(s), isNull, reason: s);
    }
  });

  group('the config', () {
    late Directory root;
    late File config;
    setUp(() {
      root = Directory.systemTemp.createTempSync('ext_cfg');
      LocalServer.rootForTesting = root.path;
      config = File('${root.path}/config/config.json')..createSync(recursive: true);
    });
    tearDown(() {
      LocalServer.rootForTesting = null;
      root.deleteSync(recursive: true);
    });
    Map<String, dynamic> read() => jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
    Map<String, dynamic> tunnel() => read()['tunnel'] as Map<String, dynamic>;

    test('keeps the external address when the app rewrites it for other reasons', () async {
      config.writeAsStringSync(
        jsonEncode({
          'listenAddr': '127.0.0.1:50123',
          'tunnel': {'mode': 'quick', 'external': 'my.example.org:7878'},
        }),
      );
      expect(await LocalServer.external(), 'my.example.org:7878');
      // The LAN switch, a mode change and back: the address stays.
      await LocalServer.writeConfigForTesting(mode: LocalShare.internet, lan: true);
      expect(tunnel(), containsPair('external', 'my.example.org:7878'));
      expect(tunnel()['lan'], true);
      await LocalServer.writeConfigForTesting(mode: LocalShare.off);
      expect(tunnel(), containsPair('external', 'my.example.org:7878'));
      expect(tunnel()['mode'], 'none');
      await LocalServer.writeConfigForTesting(mode: LocalShare.internet);
      expect(tunnel(), containsPair('external', 'my.example.org:7878'));
    });

    test('sets and clears it, leaving the rest', () async {
      config.writeAsStringSync(
        jsonEncode({
          'listenAddr': '127.0.0.1:50123',
          'projectsDir': '/p',
          'tunnel': {'mode': 'quick', 'lan': true},
        }),
      );
      await LocalServer.writeConfigForTesting(external: '203.0.113.7:8443');
      expect(tunnel(), containsPair('external', '203.0.113.7:8443'));
      expect(tunnel()['lan'], true);
      expect(read()['projectsDir'], '/p');
      await LocalServer.writeConfigForTesting(external: '');
      expect(tunnel().containsKey('external'), isFalse);
      expect(tunnel()['mode'], 'quick');
    });
  });
}

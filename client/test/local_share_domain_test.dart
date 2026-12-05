import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/state/local_server.dart';

void main() {
  final token = base64.encode(utf8.encode('{"a":"acct","t":"7f0c8e4e-tunnel","s":"c2VjcmV0"}'));

  test('the token is found in what the Cloudflare dashboard shows', () {
    for (final s in [
      token,
      '  $token\n',
      'sudo cloudflared service install $token',
      'cloudflared.exe service install $token',
    ]) {
      expect(LocalServer.parseToken(s), token, reason: s);
    }
    for (final s in [
      '',
      'cloudflared service install',
      'eyJub3QgYSB0b2tlbiJ9',
      base64.encode(utf8.encode('{"a":"x"}')),
    ]) {
      expect(LocalServer.parseToken(s), isNull, reason: s);
    }
  });

  test('a hostname is taken from what was typed', () {
    expect(LocalServer.parseHostname('rcl.example.com'), 'rcl.example.com');
    expect(LocalServer.parseHostname('https://RCL.example.com/'), 'rcl.example.com');
    expect(LocalServer.parseHostname(' rcl.example.com '), 'rcl.example.com');
    for (final s in ['', 'localhost', 'rcl.example.com:8443', 'rcl.example.com/path', 'https://']) {
      expect(LocalServer.parseHostname(s), isNull, reason: s);
    }
  });
}

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/permission_card.dart';
import 'package:remote_cl/ui/theme.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

PermissionRequest _bash(Map<String, dynamic> input) =>
    PermissionRequest(sessionId: 's', requestId: 'r', kind: 'tool', toolName: 'Bash', input: input);

const _why = 'Do you want to allow this curl command to access example.com?';

void main() {
  test('the subtitle is the request\'s description, when it has one', () {
    expect(permissionSubtitle(_bash({'command': 'curl -sI https://example.com', 'description': ' $_why\n'})), _why);
    expect(permissionSubtitle(_bash({'command': 'ls'})), isNull);
    expect(permissionSubtitle(_bash({'command': 'ls', 'description': '  '})), isNull);
    expect(permissionSubtitle(_bash({'command': 'ls', 'description': 3})), isNull);
    expect(
      permissionSubtitle(PermissionRequest(sessionId: 's', requestId: 'r', kind: 'tool', toolName: 'Bash')),
      isNull,
    );
  });

  testWidgets('a Codex approval shows why it asks, above the command', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    final ctl = conn.controller('s');
    Future<void> show(PermissionRequest req) => tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: PermissionCard(ctl: ctl, req: req),
          ),
        ),
      ),
    );

    await show(_bash({'command': 'curl -sI https://example.com', 'description': _why}));
    expect(find.text(_why), findsOneWidget);
    final command = find.textContaining(r'$ curl -sI https://example.com', findRichText: true);
    expect(command, findsOneWidget);
    expect(tester.getTopLeft(find.text(_why)).dy, lessThan(tester.getTopLeft(command).dy));

    await show(_bash({'command': 'ls'}));
    expect(find.text(_why), findsNothing);
    expect(find.textContaining(r'$ ls', findRichText: true), findsOneWidget);
  });
}

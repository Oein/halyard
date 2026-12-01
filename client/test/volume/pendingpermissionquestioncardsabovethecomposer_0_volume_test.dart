// Pending permission cards above the composer: each card is capped on its own
// at 60% of the full window height, so several cards (or one card with the
// phone keyboard up) push the composer off screen and overflow the column.
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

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

class _Device {
  const _Device(this.name, this.size, {this.inset = 0, this.phone = false});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
}

PermissionRequest _bash(String id, String command, int sec) => PermissionRequest(
  sessionId: 's',
  requestId: id,
  kind: 'tool',
  toolName: 'Bash',
  input: {'command': command},
  suggestions: [
    {
      'type': 'addRules',
      'rules': [
        for (var i = 0; i < 6; i++) {'toolName': 'Bash', 'ruleContent': 'some-really-long-command-prefix-number-$i:*'},
      ],
    },
    {'type': 'setMode', 'mode': 'acceptEdits'},
  ],
  createdAt: DateTime(2026, 1, 1, 0, 0, sec),
);

FlutterExceptionHandler? _oldOnError;

Future<List<String>> _pump(WidgetTester tester, _Device d, List<PermissionRequest> reqs) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  }
  addTearDown(tester.view.reset);
  final errors = <String>[];
  _oldOnError = FlutterError.onError;
  FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: d.phone
          ? SessionView(conn: conn, sessionId: 's')
          : Scaffold(
              body: SessionView(conn: conn, sessionId: 's', embedded: true),
            ),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  for (final r in reqs) {
    ctl.addPending(r);
  }
  await tester.pump();
  await tester.pump();
  return errors;
}

void main() {
  final hugeBash = [for (var i = 0; i < 400; i++) 'echo "line $i ${'x' * 120}"'].join('\n');

  Future<void> check(WidgetTester tester, _Device d, List<PermissionRequest> reqs) async {
    final errors = await _pump(tester, d, reqs);
    final visibleBottom = d.size.height - d.inset;
    final send = find.byIcon(Icons.send_rounded);
    final composer = find.byKey(const ValueKey('composer'));
    final problems = <String>[];
    if (errors.isNotEmpty) problems.add('errors: ${errors.toSet().toList()}');
    if (composer.evaluate().isEmpty) {
      problems.add('composer not built');
    } else {
      final r = tester.getRect(composer);
      if (r.bottom > visibleBottom + 0.5) {
        problems.add('composer bottom ${r.bottom.toStringAsFixed(0)} > visible ${visibleBottom.toStringAsFixed(0)}');
      }
    }
    if (send.evaluate().isEmpty) {
      problems.add('send button not built');
    } else {
      final r = tester.getRect(send);
      if (r.bottom > visibleBottom + 0.5) {
        problems.add('send button bottom ${r.bottom.toStringAsFixed(0)} > visible ${visibleBottom.toStringAsFixed(0)}');
      }
      if (send.hitTestable().evaluate().isEmpty) problems.add('send button not hit-testable');
    }
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _oldOnError;
    expect(problems, isEmpty, reason: '${d.name} with ${reqs.length} pending request(s)');
  }

  const multi = [
    _Device('phone', Size(390, 844), phone: true),
    _Device('tablet', Size(820, 1180)),
    _Device('desktop', Size(1280, 800)),
    _Device('small desktop', Size(1000, 640)),
  ];
  for (final d in multi) {
    testWidgets('three pending Bash requests keep the composer reachable @ ${d.name}', (tester) async {
      await check(tester, d, [_bash('r1', hugeBash, 1), _bash('r2', hugeBash, 2), _bash('r3', hugeBash, 3)]);
    });
  }

  const keyboard = [
    _Device('phone+kb', Size(390, 844), inset: 336, phone: true),
    _Device('small phone+kb', Size(375, 667), inset: 260, phone: true),
    _Device('tiny phone+kb', Size(320, 568), inset: 253, phone: true),
  ];
  for (final d in keyboard) {
    testWidgets('one pending Bash request with the keyboard up keeps the composer reachable @ ${d.name}', (
      tester,
    ) async {
      await check(tester, d, [_bash('r1', hugeBash, 1)]);
    });
  }
}

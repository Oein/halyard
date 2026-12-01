// Pending permission cards above the composer. Each card is capped on its own
// at 60% of the whole window (MediaQuery.sizeOf), ignoring the keyboard, the
// composer and the other cards. On a phone with the keyboard up (after
// tapping "거부…", which autofocuses the reason field) a single card with a
// 200-line Bash command pushes the send button under the keyboard; on a small
// desktop three cards push the composer off screen and hide the later cards'
// buttons.
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/permission_card.dart';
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
  final bash200 = [for (var i = 0; i < 200; i++) 'echo "line $i ${'x' * 80}"'].join('\n');

  List<String> layoutProblems(WidgetTester tester, _Device d, List<String> errors) {
    final visibleBottom = d.size.height - d.inset;
    final problems = <String>[];
    final overflow = errors.where((e) => e.contains('overflowed')).toSet();
    if (overflow.isNotEmpty) problems.add('errors: ${overflow.toList()}');
    final send = find.byIcon(Icons.send_rounded);
    if (send.evaluate().isEmpty) {
      problems.add('send button not built');
    } else {
      final r = tester.getRect(send);
      if (r.bottom > visibleBottom + 0.5) {
        problems.add('send bottom ${r.bottom.toStringAsFixed(0)} > visible ${visibleBottom.toStringAsFixed(0)}');
      }
      if (send.hitTestable().evaluate().isEmpty) problems.add('send button not hit-testable');
    }
    return problems;
  }

  testWidgets('phone with keyboard up: one card with a 200-line command keeps the composer visible', (tester) async {
    const d = _Device('phone+kb', Size(390, 844), inset: 336, phone: true);
    // Start with no keyboard, tap 거부… (autofocuses the reason field), then
    // the keyboard comes up.
    final errors = await _pump(tester, const _Device('phone', Size(390, 844), phone: true), [_bash('r1', bash200, 1)]);
    await tester.tap(find.text('거부…'));
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pump();
    await tester.pump();
    final problems = layoutProblems(tester, d, errors);
    final deny = find.widgetWithText(FilledButton, '거부');
    if (deny.evaluate().isEmpty) {
      problems.add('deny button not built');
    } else {
      final r = tester.getRect(deny);
      if (r.bottom > d.size.height - d.inset + 0.5) {
        problems.add('deny bottom ${r.bottom.toStringAsFixed(0)} under the keyboard');
      }
    }
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _oldOnError;
    expect(problems, isEmpty);
  });

  testWidgets('small desktop: three pending cards keep the composer and every card reachable', (tester) async {
    const d = _Device('small desktop', Size(1000, 640));
    final errors = await _pump(tester, d, [for (var i = 1; i <= 3; i++) _bash('r$i', bash200, i)]);
    final problems = layoutProblems(tester, d, errors);
    final cards = find.byType(PermissionCard);
    for (var i = 0; i < cards.evaluate().length; i++) {
      final r = tester.getRect(cards.at(i));
      if (r.top >= d.size.height - 24) problems.add('card ${i + 1} top ${r.top.toStringAsFixed(0)} off screen');
    }
    final allow = find.widgetWithText(FilledButton, '허용');
    final reachable = allow.hitTestable().evaluate().length;
    if (reachable < 1) problems.add('no Allow button hit-testable');
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _oldOnError;
    expect(problems, isEmpty);
  });
}

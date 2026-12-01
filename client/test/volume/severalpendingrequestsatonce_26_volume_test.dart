// Several pending permission requests at once (parallel tool calls or
// subagents), each with a large input. Each card is capped on its own at 60%
// of the window height, so the caps add up past the screen: the column
// overflows, the composer is pushed off screen and the later cards (with
// their Allow buttons) fall outside the window.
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
  final hugeBash = [for (var i = 0; i < 400; i++) 'echo "line $i ${'x' * 120}"'].join('\n');

  Future<void> check(WidgetTester tester, _Device d, int n) async {
    final reqs = [for (var i = 1; i <= n; i++) _bash('r$i', hugeBash, i)];
    final errors = await _pump(tester, d, reqs);
    final visibleBottom = d.size.height - d.inset;
    final problems = <String>[];
    if (errors.isNotEmpty) problems.add('errors: ${errors.toSet().toList()}');
    final composer = find.byKey(const ValueKey('composer'));
    if (composer.evaluate().isEmpty) {
      problems.add('composer not built');
    } else {
      final r = tester.getRect(composer);
      if (r.bottom > visibleBottom + 0.5) {
        problems.add(
          'composer top ${r.top.toStringAsFixed(0)} bottom ${r.bottom.toStringAsFixed(0)} '
          '> visible ${visibleBottom.toStringAsFixed(0)}',
        );
      }
    }
    final send = find.byIcon(Icons.send_rounded);
    if (send.evaluate().isEmpty || send.hitTestable().evaluate().isEmpty) {
      problems.add('send button not hit-testable');
    }
    // Every pending request must be reachable. The oldest shows in full; the
    // rest wait behind a "N개 더 보기" row, which must be in view and open
    // them all in the same bounded region.
    final more = find.textContaining('${n - 1}개 더 보기');
    if (more.hitTestable().evaluate().isEmpty) {
      problems.add('no hit-testable "${n - 1}개 더 보기" for the other requests');
    } else {
      await tester.tap(more);
      await tester.pump();
      final r = tester.getRect(composer);
      if (r.bottom > visibleBottom + 0.5) problems.add('composer pushed down to ${r.bottom} once opened');
    }
    final cards = find.byType(PermissionCard);
    final count = cards.evaluate().length;
    if (count != n) problems.add('built $count of $n cards');
    // Opened, they follow one another in the region's one scroll: each comes
    // into view as that region scrolls to it.
    for (var i = count - 1; i >= 0; i--) {
      await tester.ensureVisible(cards.at(i));
      await tester.pump();
      final r = tester.getRect(cards.at(i));
      if (r.top >= visibleBottom - 24) {
        problems.add(
          'card ${i + 1} top ${r.top.toStringAsFixed(0)} is outside visible ${visibleBottom.toStringAsFixed(0)}',
        );
      }
    }
    final allow = find.widgetWithText(FilledButton, '허용');
    final reachable = allow.hitTestable().evaluate().length;
    if (reachable == 0) problems.add('no Allow button is hit-testable');
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _oldOnError;
    expect(problems, isEmpty, reason: '${d.name} with $n pending requests');
  }

  const devices = [
    _Device('phone', Size(390, 844), phone: true),
    _Device('phone+kb', Size(390, 844), inset: 336, phone: true),
    _Device('desktop', Size(1280, 800)),
    _Device('small desktop', Size(1000, 640)),
  ];
  for (final d in devices) {
    for (final n in [2, 3]) {
      testWidgets('$n pending requests with large input stay in one bounded region @ ${d.name}', (tester) async {
        await check(tester, d, n);
      });
    }
  }
  testWidgets('3 pending requests with large input stay in one bounded region @ tablet', (tester) async {
    await check(tester, const _Device('tablet', Size(820, 1180)), 3);
  });
}

// Pending request cards: each card is capped at 60% of the full window
// height (MediaQuery.sizeOf), ignoring the keyboard inset, the app bar, the
// safe area, the embedded header and the composer. A single tall card then
// overflows the conversation Column and pushes the composer below the
// visible area.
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

PermissionRequest _bash(String command) => PermissionRequest(
  sessionId: 's',
  requestId: 'r1',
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
  createdAt: DateTime(2026, 1, 1),
);

PermissionRequest _question() => PermissionRequest(
  sessionId: 's',
  requestId: 'q1',
  kind: 'question',
  toolName: 'AskUserQuestion',
  input: {
    'questions': [
      for (var q = 0; q < 4; q++)
        {
          'question': 'Question $q: ${'which of these long options should we take for the refactor? ' * 3}',
          'header': 'Header $q',
          'multiSelect': q.isOdd,
          'options': [
            for (var o = 0; o < 4; o++)
              {
                'label': 'Option $o ${'with a pretty long label that goes on and on ' * 3}',
                'description': 'Description $o ' * 30,
              },
          ],
        },
    ],
  },
);

PermissionRequest _menu(int n) => PermissionRequest(
  sessionId: 's',
  requestId: 'm1',
  kind: 'menu',
  input: {
    'title': 'Pick one ${'very long title ' * 10}',
    'body': 'Body line ${'that is long ' * 80}',
    'options': [
      for (var i = 1; i <= n; i++)
        {'number': i, 'label': 'Option $i ${'long label ' * 8}', 'description': 'desc ' * 20},
    ],
    'selected': 1,
  },
);

FlutterExceptionHandler? _oldOnError;

Future<List<String>> _pump(WidgetTester tester, _Device d, PermissionRequest req) async {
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
  ctl.addPending(req);
  await tester.pump();
  await tester.pump();
  return errors;
}

void main() {
  final hugeBash = [for (var i = 0; i < 400; i++) 'echo "line $i ${'x' * 120}"'].join('\n');

  Future<void> check(WidgetTester tester, _Device d, PermissionRequest req) async {
    final errors = await _pump(tester, d, req);
    final visibleBottom = d.size.height - d.inset;
    final problems = <String>[];
    final overflow = errors.where((e) => e.contains('overflowed')).toSet().toList();
    if (overflow.isNotEmpty) problems.add('overflow: $overflow');

    final composer = find.byKey(const ValueKey('composer'));
    if (composer.evaluate().isEmpty) {
      problems.add('composer not built');
    } else {
      final r = tester.getRect(composer);
      if (r.bottom > visibleBottom + 0.5) {
        problems.add(
          'composer ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)} '
          'past visible bottom ${visibleBottom.toStringAsFixed(0)}',
        );
      }
    }
    final send = find.byIcon(Icons.send_rounded);
    if (send.evaluate().isEmpty) {
      problems.add('send button not built');
    } else {
      final r = tester.getRect(send);
      if (r.bottom > visibleBottom + 0.5 || send.hitTestable().evaluate().isEmpty) {
        problems.add(
          'send button at ${r.top.toStringAsFixed(0)} not reachable (visible ${visibleBottom.toStringAsFixed(0)})',
        );
      }
    }
    // The card's scroll viewport must end above the visible bottom too.
    final card = find.byType(PermissionCard);
    if (card.evaluate().isNotEmpty) {
      final vp = tester.getRect(find.ancestor(of: card, matching: find.byType(SingleChildScrollView)).first);
      if (vp.bottom > visibleBottom + 0.5) {
        problems.add('card viewport ${vp.top.toStringAsFixed(0)}..${vp.bottom.toStringAsFixed(0)} past visible bottom');
      }
    }
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _oldOnError;
    expect(problems, isEmpty, reason: '${d.name}: ${req.kind} card');
  }

  const phoneKb = _Device('phone+kb', Size(390, 844), inset: 336, phone: true);
  const phone = _Device('phone', Size(390, 844), phone: true);
  const desktop = _Device('desktop', Size(1280, 800));

  testWidgets('one 400-line Bash request with the keyboard open keeps the composer reachable', (tester) async {
    await check(tester, phoneKb, _bash(hugeBash));
  });

  testWidgets('one 400-line Bash request without the keyboard does not overflow on a phone', (tester) async {
    await check(tester, phone, _bash(hugeBash));
  });

  testWidgets('a long question card does not overflow on desktop', (tester) async {
    await check(tester, desktop, _question());
  });

  testWidgets('a 200-option menu card does not overflow on desktop', (tester) async {
    await check(tester, desktop, _menu(200));
  });
}

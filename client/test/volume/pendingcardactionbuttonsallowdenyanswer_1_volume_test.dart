// A pending card clamped to part of the screen must keep its action buttons
// (allow / deny / suggestions, 답하기 / 건너뛰기) on screen and tappable
// without the user first discovering that the card itself scrolls.
import 'dart:typed_data';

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
  const _Device(this.name, this.size, {this.inset = 0, this.phone = true});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
}

const _devices = [
  _Device('375x667+kb260', Size(375, 667), inset: 260),
  _Device('320x568+kb253', Size(320, 568), inset: 253),
  // Landscape with the keyboard up (844x390+kb200) leaves 114px between the
  // app bar and the keyboard: less than the composer alone (issue 3), so no
  // card fits there. Landscape without it still has to work.
  _Device('844x390', Size(844, 390)),
  _Device('390x844', Size(390, 844)),
  _Device('390x844+kb336', Size(390, 844), inset: 336),
  _Device('small desktop', Size(1000, 640), phone: false),
];

PermissionRequest _bash() => PermissionRequest(
  sessionId: 's',
  requestId: 'r1',
  kind: 'tool',
  toolName: 'Bash',
  input: {
    'command': [for (var i = 0; i < 60; i++) 'echo "line $i ${'x' * 80}"'].join('\n'),
  },
  suggestions: [
    {
      'type': 'addRules',
      'rules': [
        {'toolName': 'Bash', 'ruleContent': 'echo:*'},
      ],
    },
    {'type': 'setMode', 'mode': 'acceptEdits'},
    {
      'type': 'addDirectories',
      'directories': ['/home/user/projects/app'],
    },
  ],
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
          'question': 'Question $q: ${'which of these options should we take for the refactor? ' * 3}',
          'header': 'Header $q',
          'multiSelect': q.isOdd,
          'options': [
            for (var o = 0; o < 12; o++) {'label': 'Option $o ${'long label ' * 3}', 'description': 'Desc $o ' * 10},
          ],
        },
    ],
  },
);

void Function(FlutterErrorDetails)? _old;

Future<List<String>> _pump(WidgetTester tester, _Device d, PermissionRequest req) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 20);
    tester.view.viewPadding = const FakeViewPadding(top: 20);
  }
  addTearDown(tester.view.reset);
  final errors = <String>[];
  _old = FlutterError.onError;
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

/// Each control must be built, inside the visible area (above the keyboard)
/// and hit-testable as the card first appears.
List<String> _offscreen(WidgetTester tester, _Device d, List<String> controls) {
  final visible = d.size.height - d.inset;
  final bad = <String>[];
  for (final c in controls) {
    final f = find.text(c);
    if (f.evaluate().isEmpty) {
      bad.add('"$c" not built');
      continue;
    }
    final r = tester.getRect(f.first);
    final hit = f.first.hitTestable().evaluate().isNotEmpty;
    if (r.top < 0 || r.bottom > visible || !hit) {
      bad.add('"$c" at ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)} hit=$hit (visible 0..$visible)');
    }
  }
  return bad;
}

/// Brings [c] into view the way a user would: by scrolling the card's own
/// pinned footer, never the page.
Future<void> _scrollTo(WidgetTester tester, String c) async {
  final f = find.text(c);
  if (f.evaluate().isEmpty) return;
  await tester.ensureVisible(f.first);
  await tester.pump();
}

/// Where the screen has room, every action shows as the card appears. On
/// a small phone with the keyboard up (some 120-220px between the app bar
/// and the composer) six buttons cannot all fit: there the main answers
/// must show at once, and the others be in the card's footer, a short
/// scroll away, never under the composer or the keyboard.
bool _roomy(_Device d) => d.size.height - d.inset >= 500;

void main() {
  for (final d in _devices) {
    testWidgets('Bash with long command and 3 suggestions keeps its buttons on screen @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, _bash());
      final labels = [for (final s in _bash().suggestions) suggestionLabel(s)];
      final secondary = [...labels, '터미널에서 답하기'];
      final bad = _offscreen(tester, d, ['허용', '거부…', if (_roomy(d)) ...secondary]);
      if (!_roomy(d)) {
        for (final c in secondary) {
          await _scrollTo(tester, c);
          bad.addAll(_offscreen(tester, d, [c]));
        }
      }
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} bad=$bad');
      expect(errors, isEmpty, reason: 'layout errors');
      expect(bad, isEmpty, reason: 'action buttons out of view @ ${d.name}');
    });

    testWidgets('AskUserQuestion 4x12 keeps 답하기 / 건너뛰기 on screen @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, _question());
      final bad = _offscreen(tester, d, ['답하기', '건너뛰기']);
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} bad=$bad');
      expect(errors, isEmpty, reason: 'layout errors');
      expect(bad, isEmpty, reason: 'action buttons out of view @ ${d.name}');
    });
  }
}

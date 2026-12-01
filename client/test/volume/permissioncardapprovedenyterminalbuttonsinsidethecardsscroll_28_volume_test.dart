// One Bash permission request with a long command and addRules suggestions
// carrying long rule contents. The card's action buttons (allow, deny, the
// suggestions, 터미널에서 답하기) must be on screen and tappable as the card
// appears, and a drag on the 240px tool-input box (which covers most of the
// card) must not be the only way to reach them.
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
import 'package:remote_cl/ui/timeline.dart';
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
  _Device('phone 390x844', Size(390, 844)),
  _Device('phone 390x844+kb336', Size(390, 844), inset: 336),
  _Device('small desktop 1000x640', Size(1000, 640), phone: false),
];

PermissionRequest _bash() => PermissionRequest(
  sessionId: 's',
  requestId: 'r1',
  kind: 'tool',
  toolName: 'Bash',
  input: {
    'command': [for (var i = 0; i < 40; i++) 'cd /srv/app && ./scripts/run.sh --step $i ${'--flag-value ' * 6}']
        .join('\n'),
    'description': 'Run the long build script',
  },
  suggestions: [
    {
      'type': 'addRules',
      'rules': [
        {'toolName': 'Bash', 'ruleContent': 'cd /srv/app && ./scripts/run.sh --step:*'},
        {'toolName': 'Bash', 'ruleContent': 'npm run build -- --workspace packages/very-long-package-name:*'},
      ],
    },
    {
      'type': 'addRules',
      'rules': [
        {'toolName': 'Bash', 'ruleContent': 'docker compose -f /srv/app/deploy/docker-compose.production.yml up:*'},
      ],
    },
  ],
);

void Function(FlutterErrorDetails)? _old;

Future<List<String>> _pump(WidgetTester tester, _Device d) async {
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
  ctl.addPending(_bash());
  await tester.pump();
  await tester.pump();
  return errors;
}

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

void main() {
  for (final d in _devices) {
    testWidgets('long Bash + long addRules: buttons visible without scrolling the card @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d);
      final labels = [for (final s in _bash().suggestions) suggestionLabel(s)];
      final controls = ['허용', '거부…', ...labels, '터미널에서 답하기'];
      final bad = _offscreen(tester, d, controls);

      // A drag on the tool-input box (what a finger lands on most) should
      // bring the buttons into view if they were not already.
      final box = find.ancestor(of: find.byType(ToolInputView), matching: find.byType(SingleChildScrollView)).first;
      await tester.drag(box, const Offset(0, -2000));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final afterDrag = _offscreen(tester, d, controls);

      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} bad=$bad afterDrag=$afterDrag');
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      expect(errors, isEmpty, reason: 'layout errors @ ${d.name}');
      expect(bad, isEmpty, reason: 'action buttons out of view as the card appears @ ${d.name}');
      expect(afterDrag, isEmpty, reason: 'dragging the tool-input box never reveals the buttons @ ${d.name}');
    });
  }
}

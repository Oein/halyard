// A Bash permission request with a short command but suggestions whose
// labels are long: one addRules with six long Bash(prefix:*) rules and one
// addDirectories with six long paths. suggestionLabel joins them all into one
// unbounded label, so the suggestion buttons grow to many lines. The card's
// action buttons (allow, deny, the suggestions, 터미널에서 답하기) must still be
// on screen and tappable as the card appears, and each suggestion button must
// stay a reasonable height.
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
  _Device('phone 390x844', Size(390, 844)),
  _Device('phone 390x844+kb336', Size(390, 844), inset: 336),
  _Device('tablet 820x1180', Size(820, 1180), phone: false),
  _Device('desktop 1280x800', Size(1280, 800), phone: false),
  _Device('small desktop 1000x640', Size(1000, 640), phone: false),
];

PermissionRequest _bash() => PermissionRequest(
  sessionId: 's',
  requestId: 'r1',
  kind: 'tool',
  toolName: 'Bash',
  input: {'command': 'npm run build', 'description': 'Build'},
  suggestions: [
    {
      'type': 'addRules',
      'rules': [
        for (final c in [
          'npm run build -- --workspace packages/very-long-package-name',
          'cd /srv/app/services/backend && ./scripts/run-integration-tests.sh',
          'docker compose -f /srv/app/deploy/docker-compose.production.yml up',
          'git -C /home/user/projects/monorepo/packages/frontend status',
          'pnpm --filter @company/some-really-long-workspace-name test',
          'python3 -m pytest tests/integration/test_long_module_name.py',
        ])
          {'toolName': 'Bash', 'ruleContent': '$c:*'},
      ],
    },
    {
      'type': 'addDirectories',
      'directories': [
        for (var i = 0; i < 6; i++) '/home/user/projects/monorepo/packages/some-long-package-name-$i/src',
      ],
    },
  ],
);

void Function(FlutterErrorDetails)? _oldOnError;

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
  final old = _oldOnError = FlutterError.onError;
  FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
  addTearDown(() => FlutterError.onError = old);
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
    testWidgets('long suggestion labels: buttons visible and suggestion buttons bounded @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d);
      final labels = [for (final s in _bash().suggestions) suggestionLabel(s)];
      final controls = ['허용', '거부…', ...labels, '터미널에서 답하기'];
      final bad = _offscreen(tester, d, controls);
      final heights = <String, double>{};
      for (final l in labels) {
        final f = find.ancestor(of: find.text(l), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));
        if (f.evaluate().isNotEmpty) heights[l.substring(0, 12)] = tester.getSize(f.first).height;
      }
      final tall = {
        for (final e in heights.entries)
          if (e.value > 64) e.key: e.value,
      };
      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} heights=$heights bad=$bad');
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _oldOnError;
      expect(errors, isEmpty, reason: 'layout errors @ ${d.name}');
      expect(bad, isEmpty, reason: 'action buttons out of view as the card appears @ ${d.name}');
      expect(tall, isEmpty, reason: 'suggestion buttons grow to many lines @ ${d.name}');
    });
  }
}

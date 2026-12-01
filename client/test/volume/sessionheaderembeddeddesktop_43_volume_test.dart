// The embedded (desktop) session header in a narrow split pane or window:
// bypass on with only two running agents at 260-300px, and every pill
// (bypass, agents, workflows, background) at 360/420/520px. The header row
// must not overflow, the more menu at its right end must stay on screen and
// tappable, and the session title must keep some visible width.
import 'dart:typed_data';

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

const _title = 'Refactor the authentication module';

Map<String, dynamic> _info({required bool everything}) => {
  'id': 's',
  'state': 'running',
  'title': _title,
  'cwd': '/home/u/projects/app',
  'permissionMode': 'bypassPermissions',
  'model': 'claude-opus-4-1-20250805',
  'agents': [
    for (var i = 0; i < 2; i++) {'id': 'a$i', 'running': true, 'description': 'agent $i'},
  ],
  if (everything) ...{
    'workflows': [
      for (var i = 0; i < 2; i++) {'id': 'w$i', 'name': 'workflow $i', 'running': true},
    ],
    'tasks': [
      for (var i = 0; i < 3; i++) {'id': 't$i', 'command': 'npm run watch $i', 'running': true},
    ],
  },
};

void main() {
  final cases = <(double, bool)>[(260, false), (300, false), (360, true), (420, true), (520, true)];
  for (final (paneWidth, everything) in cases) {
    final what = everything ? 'bypass + agents + workflows + background' : 'bypass + 2 agents';
    testWidgets('embedded header with $what fits a ${paneWidth.toInt()}px pane', (tester) async {
      debugIsDesktop = true;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
      addTearDown(() => FlutterError.onError = old);

      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: paneWidth,
                child: SessionView(conn: conn, sessionId: 's', embedded: true),
              ),
            ),
          ),
        ),
      );
      conn.controller('s').updateInfo(SessionInfo.fromJson(_info(everything: everything)));
      await tester.pump();
      await tester.pump();

      final seen = errors.toSet().toList();
      FlutterError.onError = old;

      expect(find.text('에이전트 2'), findsOneWidget);
      expect(seen.where((e) => e.contains('overflowed')), isEmpty, reason: 'overflow: $seen');

      final more = find.byTooltip('더보기');
      expect(more, findsOneWidget);
      final r = tester.getRect(more);
      expect(r.right, lessThanOrEqualTo(paneWidth), reason: 'more menu at $r, pane is $paneWidth wide');
      expect(more.hitTestable(), findsOneWidget, reason: 'more menu is not tappable');

      final title = find.text(_title);
      expect(title, findsOneWidget);
      final tw = tester.getSize(title).width;
      expect(tw, greaterThanOrEqualTo(40), reason: 'session title squeezed to ${tw}px');

      await tester.pumpWidget(const SizedBox());
    });
  }
}

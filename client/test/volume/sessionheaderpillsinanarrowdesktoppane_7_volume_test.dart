// A session in a narrow desktop split pane (the split layout lets a pane go
// down to 260px) with a running agent, workflow and background task, bypass
// on and a long title: the header must not overflow and the more menu at its
// right end must stay on screen and tappable.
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

void main() {
  // Pane widths: the 260px split minimum, a 420px pane (a 1000px window split
  // in two beside the sidebar), and a half of a 1280px desktop.
  for (final paneWidth in [260.0, 420.0, 560.0]) {
    testWidgets('header with running agent/workflow/task pills fits a ${paneWidth.toInt()}px pane', (tester) async {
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
      conn
          .controller('s')
          .updateInfo(
            SessionInfo.fromJson({
              'id': 's',
              'state': 'running',
              'title': 'Refactor the whole authentication module and migrate every caller ' * 3,
              'cwd': '/home/u/projects/a-very-long-project-directory-name/sub/dir',
              'permissionMode': 'bypassPermissions',
              'model': 'claude-opus-4-1-20250805',
              'agents': [
                for (var i = 0; i < 12; i++) {'id': 'a$i', 'running': true, 'description': 'agent $i'},
              ],
              'workflows': [
                for (var i = 0; i < 3; i++) {'id': 'w$i', 'name': 'workflow $i', 'running': true},
              ],
              'tasks': [
                for (var i = 0; i < 15; i++) {'id': 't$i', 'command': 'npm run watch $i', 'running': true},
              ],
            }),
          );
      await tester.pump();
      await tester.pump();

      final seen = errors.toSet().toList();
      FlutterError.onError = old;

      expect(find.text('에이전트 12'), findsOneWidget);
      expect(seen.where((e) => e.contains('overflowed')), isEmpty, reason: 'overflow: $seen');
      final more = find.byTooltip('더보기');
      expect(more, findsOneWidget);
      final r = tester.getRect(more);
      expect(r.right, lessThanOrEqualTo(paneWidth), reason: 'more menu at $r, pane is $paneWidth wide');
      expect(more.hitTestable(), findsOneWidget, reason: 'more menu is not tappable');

      await tester.pumpWidget(const SizedBox());
    });
  }
}

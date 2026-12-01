// The project row in the sidebar with all three count pills (total,
// waiting, working) at the narrow sidebar widths a user can drag to
// (AppState clamps the sidebar to 200..520): the row must not overflow and
// the "⋯" project menu button must stay inside the row.
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/sidebar.dart';
import 'package:remote_cl/ui/theme.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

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
  late AppState state;

  Future<_Conn> conn(WidgetTester tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    return _Conn(key);
  }

  void session(
    ServerConn c,
    String id,
    String? project, {
    String state = 'exited',
    bool archived = false,
    bool bypass = false,
    String? worktree,
    String? title,
    int minutesAgo = 0,
  }) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': title ?? id,
      'state': state,
      if (project != null) 'projectId': project else 'scratch': true,
      'archived': archived,
      if (bypass) 'permissionMode': 'bypassPermissions',
      'worktree': ?worktree,
      'branch': ?worktree,
      'lastActiveAt': DateTime.now().subtract(Duration(minutes: minutesAgo)).toUtc().toIso8601String(),
    });
  }

  Widget app(ServerConn c, double width, {EdgeInsets insets = EdgeInsets.zero}) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: insets),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: Sidebar(
                  conn: c,
                  selected: null,
                  onOpen: (_) {},
                  onNewSession: (_) {},
                  onNewScratch: () {},
                  onAddProject: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  for (final w in [200.0, 230.0, 264.0]) {
    testWidgets('project row with 120 sessions, 15 waiting, 30 working at ${w}px: no overflow, menu button visible', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1000, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      c.projects = [
        Project.fromJson({'id': 'p', 'name': 'my-project', 'path': '/w/my-project'}),
      ];
      for (var i = 0; i < 120; i++) {
        session(c, 's$i', 'p', state: i < 15 ? 'waiting' : (i < 45 ? 'working' : 'exited'), minutesAgo: i);
      }
      c.memory['sidebar.open'] = <String, bool>{'p': false};
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(2).join(' | ').trim();
        errors.add('${d.exceptionAsString().split('\n').first} @ $where');
      };
      Rect? menuRect;
      Rect? rowRect;
      var hit = false;
      try {
        await tester.pumpWidget(app(c, w));
        await tester.pump();
        final menu = find.byTooltip('프로젝트 메뉴');
        if (menu.evaluate().length == 1) {
          menuRect = tester.getRect(menu);
          rowRect = tester.getRect(find.ancestor(of: menu, matching: find.byType(Row)).last);
          final box = tester.renderObject<RenderBox>(menu);
          final result = HitTestResult();
          tester.binding.hitTestInView(result, menuRect.center, tester.view.viewId);
          hit = result.path.any((e) => e.target == box);
        }
        await tester.pumpWidget(const SizedBox());
      } finally {
        FlutterError.onError = old;
      }
      // ignore: avoid_print
      print('${w}px errors=$errors menu=$menuRect row=$rowRect hit=$hit');
      // Overflow errors are only printed: the "새 세션" button row above has
      // its own 1px overflow at 200px, a different issue. The project row's
      // overflow shows in the geometry below.
      expect(menuRect, isNotNull, reason: 'project menu button not found');
      expect(menuRect!.right, lessThanOrEqualTo(rowRect!.right + 0.5), reason: '⋯ button clipped at ${w}px');
      expect(menuRect.right, lessThanOrEqualTo(w + 0.5), reason: '⋯ button off the sidebar at ${w}px');
      expect(hit, isTrue, reason: '⋯ button not hit-testable at ${w}px');
    });
  }
}

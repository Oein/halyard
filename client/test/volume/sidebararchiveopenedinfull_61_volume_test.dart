// The archive (보관함) opened in full with many sessions: only what can be seen is built.

import 'dart:typed_data';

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
import 'package:remote_cl/ui/widgets.dart';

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

  testWidgets('archive with 1000 sessions opened in full builds only rows near the view', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.projects = [
      for (var i = 0; i < 5; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 1000; i++) {
      session(c, 'arch$i', 'p${i % 5}', archived: true, minutesAgo: i);
    }
    c.memory['sidebar.archived'] = true;
    await tester.pumpWidget(app(c, 264));
    await tester.pump();
    await tester.tap(find.text('992개 더 보기'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // An 800px view holds a few dozen rows; a lazy list (or a page of
    // "더 보기") builds a bounded number, not all thousand.
    final built = find.byType(SessionRow, skipOffstage: false).evaluate().length;
    // Any layout error would also fail the test through the framework.
    expect(built, lessThanOrEqualTo(200), reason: 'opened archive built $built SessionRows for 1000 archived');
    await tester.pumpWidget(const SizedBox());
  });
}

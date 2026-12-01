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
    final c = _Conn(key);
    c.projects = [
      for (final id in ['a', 'b']) Project.fromJson({'id': id, 'name': 'project $id', 'path': '/w/$id'}),
    ];
    final now = DateTime.now();
    var n = 0;
    void session(String id, String? project, String state) {
      c.sessions[id] = SessionInfo.fromJson({
        'id': id,
        'title': id,
        'state': state,
        if (project != null) 'projectId': project else 'scratch': true,
        'lastActiveAt': now.subtract(Duration(minutes: n++)).toUtc().toIso8601String(),
      });
    }

    // Project a: one running, then six stopped; b: four stopped.
    session('a-run', 'a', 'idle');
    for (var i = 0; i < 6; i++) {
      session('a-stop-$i', 'a', 'exited');
    }
    for (var i = 0; i < 4; i++) {
      session('b-stop-$i', 'b', 'exited');
    }
    // Scratch: two running among five.
    session('s-stop-0', null, 'exited');
    session('s-run-0', null, 'working');
    session('s-stop-1', null, 'exited');
    session('s-run-1', null, 'idle');
    session('s-stop-2', null, 'exited');
    return c;
  }

  Widget app(ServerConn c) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SizedBox(
          width: 300,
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
  );

  testWidgets("a project's stopped sessions fold under its running ones", (tester) async {
    await tester.binding.setSurfaceSize(const Size(300, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.memory['sidebar.open'] = <String, bool>{'a': true, 'b': true};
    await tester.pumpWidget(app(c));
    await tester.pump();
    expect(find.text('a-run'), findsOneWidget);
    // The first stopped one fades, the rest are behind the button.
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('a-stop-0')), findsOneWidget);
    expect(find.text('a-stop-1'), findsNothing);
    expect(find.text('6개 더 보기'), findsOneWidget);
    // Scratch: the running ones first, then a fading stopped one.
    expect(tester.getTopLeft(find.text('s-run-1')).dy, lessThan(tester.getTopLeft(find.text('s-stop-0')).dy));
    expect(find.text('s-stop-1'), findsNothing);
    expect(find.text('3개 더 보기'), findsOneWidget);
    // The scratch section folds.
    await tester.tap(find.text('임시 세션'));
    await tester.pump();
    expect(find.text('s-run-0'), findsNothing);
    await tester.tap(find.text('임시 세션'));
    await tester.pump();
    expect(find.text('s-run-0'), findsOneWidget);
  });

  testWidgets("a project's row stays at the top while its sessions scroll by", (tester) async {
    await tester.binding.setSurfaceSize(const Size(300, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.memory['sidebar.open'] = <String, bool>{'a': true, 'b': true};
    await tester.pumpWidget(app(c));
    await tester.pump();
    await tester.tap(find.text('6개 더 보기'));
    await tester.pump();
    final list = find.byType(CustomScrollView);
    final top = tester.getTopLeft(list).dy;
    // Scrolled into project a's sessions: its row is pinned at the top.
    await tester.drag(list, const Offset(0, -150));
    await tester.pump();
    expect(tester.getTopLeft(find.text('project a')).dy, lessThan(top + 30));
    expect(find.text('project a'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('a-run')).dy,
      lessThan(tester.getTopLeft(find.text('project a')).dy + 5),
      reason: 'its sessions scroll under it',
    );
  });
}

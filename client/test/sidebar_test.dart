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
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'notifications.setMute') {
      final update = params as Map<String, dynamic>;
      final id = update['id'] as String;
      final project = projects.firstWhere((p) => p.id == id);
      final minutes = update['minutes'] as int;
      final until = minutes <= 0 ? minutes : DateTime.now().add(Duration(minutes: minutes)).millisecondsSinceEpoch;
      final result = {'id': id, 'name': project.name, 'path': project.path, 'muteUntil': until};
      projects = [for (final p in projects) if (p.id == id) Project.fromJson(result) else p];
      notifyListeners();
      return result;
    }
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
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

  testWidgets('mobile session menu opens from the row button', (tester) async {
    final wasDesktop = debugIsDesktop;
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = wasDesktop);
    final c = await conn(tester);
    c.memory['sidebar.open'] = <String, bool>{'a': true, 'b': false};
    await tester.pumpWidget(app(c));

    final row = find.ancestor(of: find.text('a-run'), matching: find.byType(SessionRow));
    await tester.tap(find.descendant(of: row, matching: find.byTooltip('세션 메뉴')));
    await tester.pump();
    expect(find.text('이름 바꾸기…'), findsOneWidget);
    expect(find.text('보관'), findsOneWidget);
  });

  testWidgets('project do not disturb can be turned on and off from its menu', (tester) async {
    final c = await conn(tester);
    c.status = LinkStatus.connected;
    await tester.pumpWidget(ListenableBuilder(listenable: c, builder: (_, _) => app(c)));
    Future<void> toggle(String choice) async {
      final row = find.ancestor(of: find.text('project a'), matching: find.byType(Row)).first;
      await tester.tap(find.descendant(of: row, matching: find.byTooltip('프로젝트 메뉴')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('방해 금지…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text(choice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    await toggle('15분');
    expect(find.byTooltip('방해 금지 켜짐'), findsOneWidget);
    expect(c.doNotDisturbForSession('a-run'), isTrue);
    expect(c.doNotDisturbForSession('b-stop-0'), isFalse);
    expect(c.doNotDisturbForSession('s-run-0'), isFalse);
    await toggle('방해 금지 끄기');
    expect(find.byTooltip('방해 금지 켜짐'), findsNothing);
    expect(c.doNotDisturbForSession('a-run'), isFalse);
  });

  testWidgets("a project's stopped sessions fold under its running ones", (tester) async {
    await tester.binding.setSurfaceSize(const Size(300, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.memory['sidebar.open'] = <String, bool>{'a': true, 'b': true};
    await tester.pumpWidget(app(c));
    await tester.pump();
    // Three at least, running or not, then a fading one and the rest behind
    // the button.
    expect(find.text('a-run'), findsOneWidget);
    expect(find.text('a-stop-1'), findsOneWidget);
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('a-stop-2')), findsOneWidget);
    expect(find.text('a-stop-3'), findsNothing);
    expect(find.text('4개 더 보기'), findsOneWidget);
    // Four stopped: one over three shows as it is.
    expect(find.text('b-stop-3'), findsOneWidget);
    // Scratch: the running ones first.
    expect(tester.getTopLeft(find.text('s-run-1')).dy, lessThan(tester.getTopLeft(find.text('s-stop-0')).dy));
    expect(find.text('s-stop-0'), findsOneWidget);
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('s-stop-1')), findsOneWidget);
    expect(find.text('2개 더 보기'), findsOneWidget);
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
    await tester.tap(find.text('4개 더 보기'));
    await tester.pump();
    final list = find.byType(CustomScrollView);
    final top = tester.getTopLeft(list).dy;
    // Scrolled into project a's sessions: its row is pinned at the top.
    await tester.drag(list, const Offset(0, -150));
    await tester.pump();
    expect(tester.getTopLeft(find.text('project a')).dy, lessThan(top + 30));
    expect(find.text('project a'), findsOneWidget);
    // Rows are built lazily: one scrolled under the pinned row counts as
    // offstage.
    expect(
      tester.getTopLeft(find.text('a-run', skipOffstage: false)).dy,
      lessThan(tester.getTopLeft(find.text('project a')).dy + 5),
      reason: 'its sessions scroll under it',
    );
  });

  testWidgets('one button folds every project, and unfolds them', (tester) async {
    await tester.binding.setSurfaceSize(const Size(300, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.memory['sidebar.open'] = <String, bool>{'a': true, 'b': true};
    await tester.pumpWidget(app(c));
    await tester.pump();
    expect(find.text('a-run'), findsOneWidget);
    await tester.tap(find.byTooltip('프로젝트 모두 접기'));
    await tester.pump();
    expect(find.text('a-run'), findsNothing);
    expect(find.text('b-stop-0'), findsNothing);
    expect(find.text('project a'), findsOneWidget, reason: 'the projects stay, folded');
    await tester.tap(find.byTooltip('프로젝트 모두 펼치기'));
    await tester.pump();
    expect(find.text('a-run'), findsOneWidget);
    expect(find.text('b-stop-0'), findsOneWidget);
  });

  testWidgets('the archive shows eight, then fades', (tester) async {
    await tester.binding.setSurfaceSize(const Size(300, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    for (var i = 0; i < 12; i++) {
      c.sessions['arc-$i'] = SessionInfo.fromJson({
        'id': 'arc-$i',
        'title': 'arc-$i',
        'state': 'exited',
        'scratch': i.isEven,
        if (i.isOdd) 'projectId': 'a',
        'archived': true,
        'lastActiveAt': DateTime.now().subtract(Duration(hours: i + 1)).toUtc().toIso8601String(),
      });
    }
    c.memory['sidebar.archived'] = true;
    // Project a's own "4개 더 보기" out of the way (it used to be opened by
    // the test before, through fold state shared by every sidebar).
    c.memory['sidebar.open'] = <String, bool>{'a': false};
    await tester.pumpWidget(app(c));
    await tester.pump();
    expect(find.text('arc-7'), findsOneWidget);
    final actions = find.byTooltip('보관 해제');
    expect(actions, findsAtLeastNWidgets(8));
    expect(tester.getCenter(actions.at(0)).dx, tester.getCenter(actions.at(1)).dx);
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('arc-8')), findsOneWidget);
    expect(find.text('arc-9'), findsNothing);
    expect(find.text('4개 더 보기'), findsOneWidget);
  });
}

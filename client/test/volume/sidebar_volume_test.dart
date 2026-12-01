// Large volumes in the sidebar: many projects and sessions, long names,
// narrow widths, phone with the keyboard up.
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

final _long = 'very-long-project-name-' * 6;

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

  List<String> collect() {
    final errors = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (d) {
      final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(2).join(' | ').trim();
      errors.add('${d.exceptionAsString().split('\n').first} @ $where');
    };
    addTearDown(() => FlutterError.onError = old);
    return errors;
  }

  testWidgets('narrow desktop sidebar (200px): a busy project row and an archived row', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.projects = [
      Project.fromJson({'id': 'p', 'name': _long, 'path': '/w/$_long'}),
    ];
    // 120 sessions: 15 waiting, 30 working, the rest stopped.
    for (var i = 0; i < 120; i++) {
      session(c, 's$i', 'p', state: i < 15 ? 'waiting' : (i < 45 ? 'working' : 'exited'), minutesAgo: i);
    }
    session(
      c,
      'arch',
      'p',
      archived: true,
      bypass: true,
      worktree: 'feature/x',
      title: _long,
      minutesAgo: 60 * 24 * 30,
    );
    c.memory['sidebar.archived'] = true;
    c.memory['sidebar.open'] = <String, bool>{'p': false};
    final errors = collect();
    for (final w in [264.0, 230.0]) {
      await tester.pumpWidget(app(c, w));
      await tester.pump();
      // ignore: avoid_print
      print('${w}px errors: $errors');
      errors.clear();
    }
    await tester.pumpWidget(app(c, 200));
    await tester.pump();
    // ignore: avoid_print
    print(
      '200px errors: $errors, archived row built ${find.text(_long).evaluate().length}, '
      'project pills ${find.text('120').evaluate().length}',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('sidebar at its default width with 300 projects x 10 sessions: what gets built', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.projects = [
      for (var i = 0; i < 300; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 300; i++) {
      for (var j = 0; j < 10; j++) {
        session(c, 'p$i-s$j', 'p$i', state: j < 2 ? 'idle' : 'exited', minutesAgo: i * 10 + j);
      }
    }
    for (var i = 0; i < 2000; i++) {
      session(c, 'arch$i', 'p${i % 300}', archived: true, minutesAgo: 10000 + i);
    }
    for (var i = 0; i < 40; i++) {
      session(c, 'wait$i', 'p${i % 300}', state: 'waiting', minutesAgo: 3);
    }
    final errors = collect();
    final sw = Stopwatch()..start();
    await tester.pumpWidget(app(c, 264));
    await tester.pump();
    final first = sw.elapsedMilliseconds;
    sw.reset();
    // A state change: the connection notifies, the sidebar rebuilds.
    session(c, 'p0-s0', 'p0', state: 'working');
    c.notifyListeners();
    await tester.pumpWidget(app(c, 264));
    await tester.pump();
    final rebuild = sw.elapsedMilliseconds;
    final rows = find.byType(SessionRow, skipOffstage: false).evaluate().length;
    final projectRows = find.textContaining('project ', skipOffstage: false).evaluate().length;
    // ignore: avoid_print
    print('300x10: first ${first}ms, rebuild ${rebuild}ms, SessionRow elements $rows, project rows $projectRows');
    // Open the archive in full: 2000 rows in one Column.
    c.memory['sidebar.archived'] = true;
    await tester.pumpWidget(app(c, 263));
    await tester.pump();
    final more = find.textContaining('개 더 보기', skipOffstage: false);
    // ignore: avoid_print
    print('more buttons: ${more.evaluate().map((e) => (e.widget as Text?)?.data).toList()}');
    final archMore = find.text('1992개 더 보기', skipOffstage: false);
    if (archMore.evaluate().isNotEmpty) {
      await tester.ensureVisible(archMore);
      await tester.pump();
      sw.reset();
      await tester.tap(archMore);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final opened = sw.elapsedMilliseconds;
      final rows2 = find.byType(SessionRow, skipOffstage: false).evaluate().length;
      // ignore: avoid_print
      print('archive opened: ${opened}ms, SessionRow elements $rows2');
    }
    // ignore: avoid_print
    print('errors: $errors');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone: sidebar under the keyboard with the bulk bar', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    final errors = collect();
    for (final (size, kb) in [
      (const Size(390, 844), 336.0),
      (const Size(390, 844), 0.0),
      (const Size(800, 360), 0.0),
    ]) {
      errors.clear();
      await tester.binding.setSurfaceSize(size);
      final c = await conn(tester);
      c.projects = [
        Project.fromJson({'id': 'p', 'name': 'p', 'path': '/w/p'}),
      ];
      for (var i = 0; i < 30; i++) {
        session(c, 's$i', 'p', state: 'idle', minutesAgo: i);
      }
      c.usage = [
        AgentUsage.fromJson({
          'agent': 'claude',
          'windows': [
            {'name': '5h', 'usedPercent': 40},
          ],
        }),
      ];
      await tester.pumpWidget(app(c, size.width, insets: EdgeInsets.only(bottom: kb)));
      await tester.pump();
      final row = find.text('s0').hitTestable();
      if (row.evaluate().isNotEmpty) {
        await tester.longPress(row);
        await tester.pump();
      }
      final list = find.byType(CustomScrollView);
      final h = list.evaluate().isEmpty ? null : tester.getSize(list).height;
      // ignore: avoid_print
      print(
        'phone $size kb=$kb: s0 visible ${row.evaluate().isNotEmpty}, list height $h, '
        'bulk bar ${find.text('1개 선택됨').evaluate().length}, errors $errors',
      );
    }
    await tester.binding.setSurfaceSize(null);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('archive with 3000 items opened in full', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final c = await conn(tester);
    c.projects = [
      for (var i = 0; i < 5; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 3000; i++) {
      session(c, 'arch$i', 'p${i % 5}', archived: true, minutesAgo: i);
    }
    c.memory['sidebar.archived'] = true;
    final errors = collect();
    await tester.pumpWidget(app(c, 264));
    await tester.pump();
    final more = find.text('2992개 더 보기');
    final sw = Stopwatch()..start();
    await tester.tap(more);
    await tester.pump();
    final open = sw.elapsedMilliseconds;
    await tester.pump(const Duration(milliseconds: 200));
    final rows = find.byType(SessionRow, skipOffstage: false).evaluate().length;
    sw.reset();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
    await tester.pump();
    final scroll = sw.elapsedMilliseconds;
    sw.reset();
    c.notifyListeners();
    await tester.pumpWidget(app(c, 264));
    await tester.pump();
    final rebuild = sw.elapsedMilliseconds;
    // ignore: avoid_print
    print(
      'archive 3000 open: ${open}ms to open, SessionRow elements $rows, scroll frame ${scroll}ms, '
      'rebuild ${rebuild}ms, errors $errors',
    );
    await tester.pumpWidget(const SizedBox());
  });
}

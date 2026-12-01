// Sidebar with many claude --bg jobs plus several sessions waiting: the 백그라운드
// 에이전트 and 응답 필요 lists should fold into "N개 더 보기" like the sessions,
// scratch and archive lists do, so 프로젝트 stays on screen.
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
    return _Conn(key);
  }

  BackgroundJob job(int i) => BackgroundJob.fromJson({
    'id': 'job$i',
    'name': 'bg job $i',
    'intent': 'fix flaky test number $i',
    'state': i % 3 == 0 ? 'done' : 'working',
    'detail': 'step $i',
    'tempo': i % 3 == 1 ? 'idle' : 'active',
    'cwd': '/w/p${i % 4}',
    'updatedAt': DateTime.now().subtract(Duration(minutes: i * 10)).toUtc().toIso8601String(),
  });

  void session(ServerConn c, String id, String project, String st) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': id,
      'state': st,
      'projectId': project,
      'lastActiveAt': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Widget app(ServerConn c, double width, double keyboard) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: EdgeInsets.only(bottom: keyboard)),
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

  for (final (name, size, width) in [
    ('phone', const Size(390, 844), 300.0),
    ('tablet', const Size(820, 1180), 280.0),
    ('desktop', const Size(1280, 800), 264.0),
    ('small desktop', const Size(1000, 640), 264.0),
  ]) {
    testWidgets('12 background jobs + 6 waiting sessions on $name: both lists clamp, 프로젝트 stays on screen', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      c.projects = [
        for (var i = 0; i < 4; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      c.jobs = [for (var i = 0; i < 12; i++) job(i)];
      for (var i = 0; i < 6; i++) {
        session(c, 'wait$i', 'p${i % 4}', 'waiting');
      }
      await tester.pumpWidget(app(c, width, 0));
      await tester.pump();
      expect(tester.takeException(), isNull);

      final rows = find.textContaining('bg job ');
      final projectsLabel = find.text('프로젝트');
      final projTop = projectsLabel.evaluate().isEmpty ? double.infinity : tester.getTopLeft(projectsLabel).dy;
      // ignore: avoid_print
      print(
        '$name: job rows built ${rows.evaluate().length}, "프로젝트" y=$projTop, '
        'visible bottom ${size.height}, 더 보기 ${find.textContaining('더 보기').evaluate().length}',
      );
      expect(find.textContaining('더 보기'), findsWidgets, reason: 'the jobs and waiting lists have no "N개 더 보기" fold');
      // 프로젝트 and at least its first row should be on screen above the footer.
      expect(projTop, lessThan(size.height - 160), reason: 'the 프로젝트 section is pushed off screen');
    });
  }
}

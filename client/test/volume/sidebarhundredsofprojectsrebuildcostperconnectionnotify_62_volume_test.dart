// 300 projects x 10 sessions on a 1280x800 desktop: a single state push
// rebuilds the whole sidebar. What it builds and how often it re-sorts the
// sessions should follow what is on screen, not the number of projects.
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

  int sessionsOfCalls = 0;

  @override
  List<SessionInfo> sessionsOf(String? projectId) {
    sessionsOfCalls++;
    return super.sessionsOf(projectId);
  }

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

void main() {
  late AppState state;

  void session(ServerConn c, String id, String? project, {String state = 'exited', bool archived = false, int m = 0}) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': id,
      'state': state,
      if (project != null) 'projectId': project else 'scratch': true,
      'archived': archived,
      'lastActiveAt': DateTime.now().subtract(Duration(minutes: m)).toUtc().toIso8601String(),
    });
  }

  Widget app(ServerConn c) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 264,
            child: ListenableBuilder(
              listenable: c,
              builder: (context, _) => Sidebar(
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
  );

  testWidgets('300 projects x 10 sessions: one state push builds what is near the view, sorts once per project', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final c = _Conn(key);
    c.projects = [
      for (var i = 0; i < 300; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 300; i++) {
      for (var j = 0; j < 10; j++) {
        session(c, 'p$i-s$j', 'p$i', state: j < 2 ? 'idle' : 'exited', m: i * 10 + j);
      }
    }
    for (var i = 0; i < 2000; i++) {
      session(c, 'arch$i', 'p${i % 300}', archived: true, m: 10000 + i);
    }
    for (var i = 0; i < 40; i++) {
      session(c, 'wait$i', 'p${i % 300}', state: 'waiting', m: 3);
    }

    await tester.pumpWidget(app(c));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // A session.state push: the connection notifies, the sidebar rebuilds.
    c.sessionsOfCalls = 0;
    session(c, 'p0-s0', 'p0', state: 'working');
    c.notifyListeners();
    await tester.pump();
    final calls = c.sessionsOfCalls;

    final rows = find.byType(SessionRow, skipOffstage: false).evaluate().length;
    final onScreen = find.byType(SessionRow).evaluate().length;
    final headers = find.textContaining(RegExp(r'^project \d+$'), skipOffstage: false).evaluate().length;
    // ignore: avoid_print
    print(
      'sessionsOf calls per rebuild $calls, SessionRow built $rows (on screen $onScreen), project headers $headers',
    );

    // Each project's sessions filtered and sorted at most about once a build
    // (300 projects + scratch), not ~7 times.
    expect(calls, lessThanOrEqualTo(300 + 10), reason: 'sessionsOf ran $calls times in one rebuild');
    // Only rows near the viewport (a cache extent's worth) are built.
    expect(rows, lessThanOrEqualTo(120), reason: '$rows SessionRow elements built, $onScreen on screen');
    expect(headers, lessThanOrEqualTo(60), reason: '$headers project headers built');
    await tester.pumpWidget(const SizedBox());
  });
}

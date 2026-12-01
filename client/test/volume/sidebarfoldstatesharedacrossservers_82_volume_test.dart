// Two servers, each with a big archive: opening "더 보기" on one server's
// archive must not open the other server's archive in full.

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
  _Conn(DhKeyPair key, String id)
    : super(
        profile: ServerProfile(serverId: id, name: id, url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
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

  void session(ServerConn c, String id, String? project, {bool archived = false, int minutesAgo = 0}) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': id,
      'state': 'exited',
      if (project != null) 'projectId': project else 'scratch': true,
      'archived': archived,
      'lastActiveAt': DateTime.now().subtract(Duration(minutes: minutesAgo)).toUtc().toIso8601String(),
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
            child: Sidebar(
              // A new server: a new sidebar, as the home screen keys it.
              key: ValueKey(c.profile.serverId),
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
  );

  Future<(_Conn, _Conn)> twoServers(WidgetTester tester, {required int archivedA, required int archivedB}) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final a = _Conn(key, 'server-a');
    final b = _Conn(key, 'server-b');
    for (final (c, n) in [(a, archivedA), (b, archivedB)]) {
      c.projects = [
        Project.fromJson({'id': 'p0', 'name': 'project', 'path': '/w/p0'}),
      ];
      for (var i = 0; i < n; i++) {
        session(c, '${c.profile.serverId}-arch$i', 'p0', archived: true, minutesAgo: i);
      }
      c.memory['sidebar.archived'] = true;
    }
    return (a, b);
  }

  testWidgets('opening the archive in full on server A leaves server B folded', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final (a, b) = await twoServers(tester, archivedA: 20, archivedB: 2000);

    await tester.pumpWidget(app(a));
    await tester.pump();
    await tester.tap(find.text('12개 더 보기'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('접기', skipOffstage: false), findsWidgets);

    // Switch to server B: its 2000-session archive was never opened.
    await tester.pumpWidget(app(b));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // Folded, B builds its first 8 rows and one fading; opened, all 2000.
    final built = find.byType(SessionRow, skipOffstage: false).evaluate().length;
    expect(built, lessThanOrEqualTo(20), reason: 'server B built $built SessionRows for an archive never opened');
    expect(
      find.text('1992개 더 보기'),
      findsOneWidget,
      reason: "server B's archive should still be folded; it opened because server A's was",
    );
    expect(find.text('접기', skipOffstage: false), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('opening scratch in full on server A leaves server B folded', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final (a, b) = await twoServers(tester, archivedA: 0, archivedB: 0);
    for (final c in [a, b]) {
      for (var i = 0; i < 40; i++) {
        session(c, '${c.profile.serverId}-s$i', null, minutesAgo: i);
      }
    }

    await tester.pumpWidget(app(a));
    await tester.pump();
    final more = find.textContaining('개 더 보기');
    expect(more, findsOneWidget);
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('접기', skipOffstage: false), findsWidgets);

    await tester.pumpWidget(app(b));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.textContaining('개 더 보기'),
      findsOneWidget,
      reason: "server B's scratch list should still be folded; it opened because server A's was",
    );
    await tester.pumpWidget(const SizedBox());
  });
}

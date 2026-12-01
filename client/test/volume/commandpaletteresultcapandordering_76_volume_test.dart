// The command palette with many sessions: the 30-row cap and the
// commands/sessions/projects order must not hide project entries.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/palette.dart';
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

Future<void> _open(WidgetTester tester, _Conn c, AppState state) async {
  late BuildContext ctx;
  await tester.pumpWidget(
    AppScope(
      state: state,
      child: MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    ),
  );
  showPalette(ctx, conn: c, openSession: (_) {}, newSession: (_) {}, addProject: () {}, openSettings: () {});
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Scrolls the palette list to its end and returns whether [text] was built
/// at any point along the way.
Future<bool> _reachable(WidgetTester tester, String text) async {
  final listFinder = find.byType(ListView).first;
  for (var i = 0; i < 200; i++) {
    if (find.text(text).evaluate().isNotEmpty) return true;
    final pos = tester
        .state<ScrollableState>(find.descendant(of: listFinder, matching: find.byType(Scrollable)))
        .position;
    if (pos.pixels >= pos.maxScrollExtent) break;
    await tester.drag(listFinder, const Offset(0, -150));
    await tester.pumpAndSettle();
  }
  return find.text(text).evaluate().isNotEmpty;
}

void main() {
  // A heavy user: 40 live sessions in one project, a handful of others.
  Future<(_Conn, AppState)> setup(WidgetTester tester) async {
    debugIsDesktop = true;
    addTearDown(() => debugIsDesktop = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final c = _Conn(key);
    c.projects = [
      Project.fromJson({'id': 'ph', 'name': 'halyard', 'path': '/w/halyard'}),
      for (var i = 0; i < 5; i++) Project.fromJson({'id': 'p$i', 'name': 'other $i', 'path': '/w/o$i'}),
    ];
    for (var i = 0; i < 40; i++) {
      c.sessions['s$i'] = SessionInfo.fromJson({
        'id': 's$i',
        'title': 'task $i',
        'state': 'idle',
        'projectId': 'ph',
        'lastActiveAt': DateTime.now().subtract(Duration(minutes: i)).toUtc().toIso8601String(),
      });
    }
    return (c, state);
  }

  testWidgets('empty query: project entries are reachable with 40 sessions', (tester) async {
    final (c, state) = await setup(tester);
    await _open(tester, c, state);
    // Control: the scroll helper reaches the last row inside the cap.
    expect(await _reachable(tester, 'task 26'), isTrue);
    expect(
      await _reachable(tester, 'halyard에서 새 세션'),
      isTrue,
      reason: 'with an empty query the project "new session" entries fall past the 30-item cap',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('typing a project name reaches that project entry', (tester) async {
    final (c, state) = await setup(tester);
    await _open(tester, c, state);
    await tester.enterText(find.byType(TextField), 'halyard');
    await tester.pumpAndSettle();
    // The project entry first: it ranks first (its title starts with the
    // query), and the helper only scrolls down.
    expect(
      await _reachable(tester, 'halyard에서 새 세션'),
      isTrue,
      reason: 'typing "halyard" matches 40 session subtitles first; the project entry is cut by take(30)',
    );
    // Control: the scroll helper reaches the 30th match.
    expect(await _reachable(tester, 'task 29'), isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}

// A session.state push for a session nobody is looking at (a streaming
// session pushes one up to five times a second) should not rebuild the
// title bar, the menus and every other session's row. HomeScreen wraps the
// whole window in one ListenableBuilder on the connection, so every push
// rebuilds all of it (and, on macOS, re-sends the whole PlatformMenuBar).
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/home_screen.dart';
import 'package:remote_cl/ui/split_layout.dart';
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

  // What _onPush does for 'session.state'.
  void pushState(SessionInfo s) {
    sessions[s.id] = s;
    notifyListeners();
  }
}

SessionInfo _info(int i, {String state = 'idle', String? streaming}) => SessionInfo.fromJson({
  'id': 's$i',
  'title': 'session $i',
  'state': state,
  'projectId': 'p${i % 50}',
  'lastActiveAt': DateTime(2026, 1, 1).subtract(Duration(minutes: i)).toUtc().toIso8601String(),
  if (streaming != null) 'streaming': streaming,
});

void main() {
  testWidgets('a push for an unrelated session does not rebuild the title bar and menus', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    debugIsDesktop = true;
    addTearDown(() => debugIsDesktop = null);

    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final c = _Conn(key);
    c.projects = [
      for (var i = 0; i < 50; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 300; i++) {
      c.sessions['s$i'] = _info(i);
    }
    final layout = PaneLayout()..open('s0');
    layout.focused.selected = 's0';
    c.layout = layout;

    await tester.pumpWidget(
      AppScope(
        state: state,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: HomeScreen(conn: c),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(TitleBar), findsOneWidget);

    final rebuilt = <String, int>{};
    debugOnRebuildDirtyWidget = (e, builtOnce) {
      final n = e.widget.runtimeType.toString();
      rebuilt[n] = (rebuilt[n] ?? 0) + 1;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    // Ten streaming updates of session 200, which is not open anywhere.
    const pushes = 10;
    for (var k = 0; k < pushes; k++) {
      c.pushState(_info(200, state: 'working', streaming: 'reply ${'x' * k}'));
      await tester.pump(const Duration(milliseconds: 200));
    }
    debugOnRebuildDirtyWidget = null;

    final total = rebuilt.values.fold<int>(0, (a, b) => a + b);
    // ignore: avoid_print
    print(
      'per $pushes pushes: TitleBar ${rebuilt['TitleBar'] ?? 0}, Sidebar ${rebuilt['Sidebar'] ?? 0}, '
      'MacMenuBar ${rebuilt['MacMenuBar'] ?? 0}, total element rebuilds $total',
    );
    expect(rebuilt['TitleBar'] ?? 0, 0, reason: 'the title bar rebuilt on pushes for a session it does not show');
    expect(rebuilt['MacMenuBar'] ?? 0, 0, reason: 'the menu bar (re-sent over the channel on macOS) rebuilt');
  });
}

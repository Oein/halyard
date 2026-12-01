// Split panes under volume: pressing Ctrl+\ (Cmd+\) or Ctrl+Shift+\ again
// and again on a small desktop window. Each split halves the focused pane
// with no lower bound, so panes end up a few dozen pixels wide or tall and
// every row in them overflows. A split that would make a pane narrower or
// shorter than the minimum the divider drag enforces (260) should be refused.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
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
}

void main() {
  for (final shift in [false, true]) {
    final what = shift ? 'down (Ctrl+Shift+\\)' : 'right (Ctrl+\\)';
    testWidgets('splitting $what 7 times on a 1000x640 desktop keeps panes usable', (tester) async {
      debugIsDesktop = true;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 640);
      addTearDown(tester.view.reset);

      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      final c = _Conn(key);
      c.projects = [
        Project.fromJson({'id': 'p0', 'name': 'project 0', 'path': '/w/p0'}),
      ];
      for (var i = 0; i < 8; i++) {
        c.sessions['s$i'] = SessionInfo.fromJson({
          'id': 's$i',
          'title': 'session $i',
          'state': 'idle',
          'projectId': 'p0',
          'lastActiveAt': DateTime.now().toUtc().toIso8601String(),
        });
      }
      final layout = PaneLayout();
      for (var i = 0; i < 8; i++) {
        layout.open('s$i');
      }
      c.layout = layout;

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);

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
      final before = [...errors];

      // The real user path: the split shortcut, pressed again and again.
      for (var i = 0; i < 7; i++) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.backslash);
        if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump();
      }

      // Hand errors back to the framework before any expect, and unmount.
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = old;
      final groups = layout.groups.length;
      // ignore: avoid_print
      print('split $what: $groups groups, ${errors.length} errors, distinct ${errors.toSet().toList()}');
      expect(before, isEmpty, reason: 'one pane renders cleanly');
      expect(groups, greaterThan(1), reason: 'the shortcut did split');
      expect(
        errors.where((e) => e.contains('overflowed')),
        isEmpty,
        reason: 'no pane should be split below a usable size ($groups groups in 1000x640)',
      );
    });
  }
}

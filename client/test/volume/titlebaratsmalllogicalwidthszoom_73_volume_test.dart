// The desktop window at its minimum size (1000x640) with the app zoomed to
// 1.75 or 2.0 (as ⌘+ steps allow): the layout sees a window 571 or 500
// logical pixels wide, and the title bar must still lay out without
// overflowing.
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
        profile: ServerProfile(
          serverId: 'x',
          name: 'build-box',
          url: 'https://quiet-river-1234.trycloudflare.com',
          serverKey: Uint8List(32),
        ),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

void main() {
  for (final zoom in [1.75, 2.0]) {
    testWidgets('1000x640 window at zoom $zoom: the title bar does not overflow', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 640);
      addTearDown(tester.view.reset);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      final c = _Conn(key);
      c.projects = [
        Project.fromJson({'id': 'p0', 'name': 'project', 'path': '/w/p0'}),
      ];

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(1).join().trim();
        errors.add('${d.exceptionAsString().split('\n').first} @ ${where.replaceAll(RegExp(r'.*lib/ui/'), '')}');
      };
      try {
        await tester.pumpWidget(
          AppScope(
            state: state,
            child: MaterialApp(
              theme: buildTheme(Brightness.dark),
              builder: (context, child) => Zoom(zoom: zoom, child: child!),
              home: HomeScreen(conn: c),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
      } finally {
        FlutterError.onError = old;
      }
      await tester.pumpWidget(const SizedBox());
      // ignore: avoid_print
      print('zoom $zoom: ${errors.toSet().toList()}');
      expect(errors.where((e) => e.contains('home_screen.dart')).toList(), isEmpty);
    });
  }
}

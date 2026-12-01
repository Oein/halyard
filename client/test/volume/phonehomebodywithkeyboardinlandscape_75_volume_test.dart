// A phone in landscape (800x360, narrower than 840) keeps the phone home
// layout. Offline, with a two-line error in the status banner and the
// keyboard up (a rename or prompt dialog over the home list), the home body
// must not overflow.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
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
  for (final (size, kb) in [(const Size(800, 360), 200.0), (const Size(780, 360), 200.0)]) {
    testWidgets('phone home $size offline, keyboard $kb: no overflow', (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: kb);
      addTearDown(tester.view.reset);

      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      final c = _Conn(key);
      c.projects = [
        for (var i = 0; i < 50; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < 200; i++) {
        c.sessions['s$i'] = SessionInfo.fromJson({
          'id': 's$i',
          'title': 'session $i',
          'state': 'idle',
          'projectId': 'p${i % 50}',
          'lastActiveAt': DateTime.now().subtract(Duration(minutes: i)).toUtc().toIso8601String(),
        });
      }
      c.status = LinkStatus.offline;
      c.error = 'connection refused ' * 10;
      c.usage = [
        AgentUsage.fromJson({
          'agent': 'claude',
          'windows': [
            {'minutes': 300, 'usedPercent': 40},
          ],
        }),
      ];

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(
        [
          d.exceptionAsString().split('\n').first,
          ...d
              .toString()
              .split('\n')
              .where((l) => l.contains('lib/ui/') || l.contains('constraints:') || l.contains('size: Size'))
              .take(4),
        ].join(' | '),
      );
      addTearDown(() => FlutterError.onError = old);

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
      // ignore: avoid_print
      print('phone home $size kb=$kb: errors $errors');
      FlutterError.onError = old;
      await tester.pumpWidget(const SizedBox());

      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'no RenderFlex overflow: $errors');
    });
  }
}

// Many paired servers in the server menu: the actions (share, alias, add a
// server) should stay reachable without scrolling to the end of the list.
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
        profile: ServerProfile(serverId: 'x', name: 'main', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

void main() {
  for (final (label, size, desktop, count) in [
    ('desktop 1000x640', const Size(1000, 640), true, 25),
    ('desktop 1280x800', const Size(1280, 800), true, 30),
    ('phone 390x844', const Size(390, 844), false, 20),
  ]) {
    testWidgets('$label, $count servers: the menu actions are on screen when it opens', (tester) async {
      debugIsDesktop = desktop;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      for (var i = 0; i < count; i++) {
        state.servers.add(
          ServerProfile(
            serverId: 'srv$i',
            name: 'server $i',
            url: 'https://tunnel-$i.trycloudflare.com',
            serverKey: Uint8List(32),
            paired: true,
          ),
        );
      }
      final c = _Conn(key);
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
      await tester.tap(find.byTooltip(desktop ? '서버' : '서버 바꾸기').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PopupMenuItem<String>), findsWidgets);
      for (final action in ['main 별칭 정하기…', '서버 추가…']) {
        expect(
          find.text(action).hitTestable(),
          findsOneWidget,
          reason: '"$action" should be reachable without scrolling past $count server rows',
        );
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}

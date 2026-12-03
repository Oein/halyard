// Settings > 서버 목록 on a phone with long server names: each server's tile
// keeps its name to one line (as the subtitle, the server menu and the title
// bar do), so a long name or alias does not grow the tile.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/settings_screen.dart';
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

ServerProfile _profile(int i, String name) =>
    ServerProfile(serverId: 'id$i', name: name, url: 'https://server-$i.trycloudflare.com', serverKey: Uint8List(32));

void main() {
  for (final (what, name) in [
    // A cloud VM's default hostname, as sailboat reports it.
    ('EC2 hostname', 'ip-172-31-45-120.ap-northeast-2.compute.internal'),
    ('110-char name', 'my-extremely-long-server-name-${'x' * 80}'),
  ]) {
    testWidgets('server tiles stay one line with a long name ($what) on a phone', (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      app.servers.add(_profile(0, 'short'));
      for (var i = 1; i <= 40; i++) {
        app.servers.add(_profile(i, '$name-$i'));
      }
      final conn = ServerConn(
        profile: app.servers.first,
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
      const size = Size(390, 844);
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppScope(
          state: app,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: SettingsScreen(conn: conn),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('서버 목록').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      final shortTile = tester.getSize(find.ancestor(of: find.text('short'), matching: find.byType(ListTile)));
      final longTile = tester.getSize(find.ancestor(of: find.text('$name-1'), matching: find.byType(ListTile)));
      final pos = tester.state<ScrollableState>(find.byType(Scrollable).last).position;
      // ignore: avoid_print
      print('$what: short tile ${shortTile.height}, long tile ${longTile.height}, scroll ${pos.maxScrollExtent}');
      expect(
        longTile.height,
        lessThanOrEqualTo(shortTile.height),
        reason: 'a long server name wraps and grows its tile (${longTile.height} vs ${shortTile.height})',
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}

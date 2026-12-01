// Settings with long values and long lists: a long projects folder, long
// server names and addresses, many servers.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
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

final _longName = 'my-extremely-long-server-name-${'x' * 80}';

ServerProfile _profile(int i) => ServerProfile(
  serverId: 'id$i',
  name: '$_longName-$i',
  url: 'https://a-very-long-subdomain-name-$i-${'y' * 60}.trycloudflare.com',
  serverKey: Uint8List(32),
  alias: i.isEven ? 'alias $i ${'z' * 80}' : null,
);

void main() {
  for (final (name, size, desktop) in [
    ('phone', const Size(390, 844), false),
    ('tablet', const Size(820, 1180), false),
    ('small desktop', const Size(1000, 640), true),
  ]) {
    for (final category in ['이 서버', '서버 목록', '이 기기']) {
      testWidgets('settings $category with long values on $name', (tester) async {
        debugIsDesktop = desktop;
        addTearDown(() => debugIsDesktop = null);
        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
        app.deviceName = 'device ${'d' * 200}';
        for (var i = 0; i < 40; i++) {
          app.servers.add(_profile(i));
        }
        final conn = ServerConn(profile: _profile(0), identity: key, deviceName: 't', onProfileChanged: () async {});
        conn.info = ServerInfo.fromJson({
          'version': '1.2.3-${'v' * 80}',
          'claudeVersion': '2.0.0 (Claude Code) ${'c' * 80}',
          'projectsDir': '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/${'deep/' * 30}projects',
          'idleStopMinutes': 30,
        });
        await tester.binding.setSurfaceSize(size);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final errors = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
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
        await tester.tap(find.text(category).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        FlutterError.onError = old;
        final pos = tester.state<ScrollableState>(find.byType(Scrollable).last).position;
        // ignore: avoid_print
        print(
          '$name/$category: projects row ${find.text('프로젝트 폴더').evaluate().length}, servers ${find.byIcon(Icons.delete_outline).evaluate().length}; errors=$errors; scroll extent ${pos.maxScrollExtent.round()}',
        );
        expect(errors, isEmpty);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}

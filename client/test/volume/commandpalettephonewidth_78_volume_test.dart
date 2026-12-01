// The command palette on a phone in portrait: the 560-wide panel must keep a
// margin from the screen edges (its rounded corners and border on screen),
// not run edge to edge at 390 or 375 wide.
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

void main() {
  for (final (name, size) in [('phone 390x844', const Size(390, 844)), ('phone 375x667', const Size(375, 667))]) {
    testWidgets('palette keeps a margin from the screen edges: $name', (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);

      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
      final c = _Conn(key);
      c.projects = [
        for (var i = 0; i < 20; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < 50; i++) {
        c.sessions['s$i'] = SessionInfo.fromJson({
          'id': 's$i',
          'title': 'session $i ${'long title ' * 8}',
          'state': 'idle',
          'projectId': 'p${i % 20}',
          'lastActiveAt': DateTime.now().subtract(Duration(minutes: i)).toUtc().toIso8601String(),
        });
      }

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

      // The palette's panel: the Material that holds the search field,
      // nearest to it with a rounded shape.
      final panel = find
          .ancestor(of: find.byType(TextField), matching: find.byType(Material))
          .evaluate()
          .map((e) => e.widget as Material)
          .firstWhere((m) => m.shape is RoundedRectangleBorder);
      final rect = tester.getRect(find.byWidget(panel));

      expect(
        rect.left,
        greaterThanOrEqualTo(8),
        reason: 'palette $rect touches the left edge of a ${size.width} screen',
      );
      expect(
        rect.right,
        lessThanOrEqualTo(size.width - 8),
        reason: 'palette $rect touches the right edge of a ${size.width} screen',
      );

      await tester.pumpWidget(const SizedBox());
    });
  }
}

// The command palette with many sessions on portrait phones with the
// keyboard up (the search field has autofocus, so the keyboard always opens
// with it). After scrolling to the end, the last row must sit above the
// keyboard so it can be tapped.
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
  for (final (name, size, kb) in [
    ('375x667, keyboard 260', const Size(375, 667), 260.0),
    ('390x844, keyboard 336', const Size(390, 844), 336.0),
  ]) {
    testWidgets('palette last row reachable above the keyboard: $name', (tester) async {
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
        for (var i = 0; i < 200; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < 800; i++) {
        c.sessions['s$i'] = SessionInfo.fromJson({
          'id': 's$i',
          'title': 'session $i ${'long title ' * 8}',
          'state': i < 30 ? 'waiting' : 'idle',
          'projectId': 'p${i % 200}',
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

      final keyboardTop = size.height - kb;
      final listFinder = find.byType(ListView).first;
      final list = tester.getRect(listFinder);
      await tester.drag(listFinder, const Offset(0, -20000));
      await tester.pumpAndSettle();
      final rows = find.descendant(of: listFinder, matching: find.byType(InkWell));
      final lastRow = tester.getRect(rows.last);

      expect(
        list.bottom,
        lessThanOrEqualTo(keyboardTop + 0.5),
        reason: 'list $list runs under the keyboard (top $keyboardTop)',
      );
      expect(
        lastRow.bottom,
        lessThanOrEqualTo(keyboardTop + 0.5),
        reason: 'last row $lastRow stays under the keyboard (top $keyboardTop) after scrolling to the end',
      );

      await tester.pumpWidget(const SizedBox());
    });
  }
}

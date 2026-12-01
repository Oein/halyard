// The command palette with many sessions on short screens: a phone in
// landscape (with and without the keyboard) and a small desktop window at a
// high zoom. The dialog must fit the room left: no overflow, and the list
// must end above the keyboard.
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
  for (final (name, size, kb, desktop) in [
    ('phone landscape', const Size(844, 390), 0.0, false),
    ('phone landscape, keyboard up', const Size(844, 390), 200.0, false),
    ('desktop 1000x640 at zoom 1.75', const Size(1000 / 1.75, 640 / 1.75), 0.0, true),
    ('desktop 1000x640 at zoom 2.0', const Size(500, 320), 0.0, true),
  ]) {
    testWidgets('palette with 800 sessions fits: $name', (tester) async {
      debugIsDesktop = desktop;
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

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      addTearDown(() => FlutterError.onError = old);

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

      final visibleBottom = size.height - kb;
      final field = tester.getRect(find.byType(TextField));
      final list = tester.getRect(find.byType(ListView).first);
      FlutterError.onError = old;

      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'palette overflowed: $errors');
      expect(field.top, greaterThanOrEqualTo(0), reason: 'search field above the screen: $field');
      expect(field.bottom, lessThanOrEqualTo(visibleBottom), reason: 'search field under the keyboard: $field');
      expect(
        list.bottom,
        lessThanOrEqualTo(visibleBottom + 0.5),
        reason: 'list $list runs past the visible bottom $visibleBottom (keyboard $kb)',
      );

      await tester.pumpWidget(const SizedBox());
    });
  }
}

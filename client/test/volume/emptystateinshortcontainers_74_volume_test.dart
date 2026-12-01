// EmptyState in short panes: a big phone in landscape (932x430, 852x393) with
// no session open shows the home centre's empty message, and the fresh session
// state shows one in the timeline. Neither may overflow, with or without the
// keyboard up, and their action buttons must stay on screen.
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
  for (final (size, kb, desktop) in [
    // Short tablets in landscape: phones in landscape now keep the phone
    // layout, which has no centre empty state.
    (const Size(1180, 620), 0.0, false),
    (const Size(1024, 600), 0.0, false),
    (const Size(1180, 640), 300.0, false),
    (const Size(1000, 640), 0.0, true),
  ]) {
    testWidgets('home centre empty state @ $size kb $kb: no overflow, buttons on screen', (tester) async {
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
        for (var i = 0; i < 5; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      c.status = LinkStatus.connected;

      final errors = <String>[];
      final creators = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        errors.add(d.exceptionAsString().split('\n').first);
        if (d.exceptionAsString().contains('overflowed')) {
          creators.add(d.toString().split('\n').where((l) => l.contains('widgets.dart')).join(' | '));
        }
      };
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

      final empty = find.byType(EmptyState);
      final found = empty.evaluate().length;
      final emptyRect = found > 0 ? tester.getRect(empty.first) : null;
      final btn = find.descendant(of: empty, matching: find.text('새 세션'));
      final btnRect = btn.evaluate().isNotEmpty ? tester.getRect(btn.first) : null;
      // ignore: avoid_print
      print('empty state $emptyRect, button $btnRect, errors $errors, from $creators');
      FlutterError.onError = old;
      await tester.pumpWidget(const SizedBox());

      expect(found, greaterThan(0), reason: 'the home centre shows its empty state');
      expect(
        errors.where((e) => e.contains('overflowed')),
        isEmpty,
        reason: 'no RenderFlex overflow: $errors from $creators',
      );
      expect(btnRect, isNotNull);
      expect(btnRect!.bottom, lessThanOrEqualTo(size.height - kb), reason: 'new session button $btnRect');
    });
  }
}

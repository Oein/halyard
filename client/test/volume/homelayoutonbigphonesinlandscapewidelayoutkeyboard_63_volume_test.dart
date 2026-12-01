// A big phone in landscape (852x393, 932x430) is at least 840 wide, so the
// home screen picks the wide layout. With a session open and the keyboard
// up, the input must stay above the keyboard and nothing may overflow.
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
  for (final (size, kb) in [(const Size(852, 393), 200.0), (const Size(932, 430), 210.0)]) {
    testWidgets('big phone landscape $size, keyboard $kb: input above the keyboard, no overflow', (tester) async {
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
        for (var i = 0; i < 20; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < 50; i++) {
        c.sessions['s$i'] = SessionInfo.fromJson({
          'id': 's$i',
          'title': 'session $i',
          'state': 'idle',
          'projectId': 'p${i % 20}',
          'lastActiveAt': DateTime.now().subtract(Duration(minutes: i)).toUtc().toIso8601String(),
        });
      }
      c.status = LinkStatus.connected;
      c.layout = PaneLayout()..open('s1');

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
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

      final field = find.byType(TextField);
      expect(field, findsWidgets, reason: 'the session input is on screen');
      final r = tester.getRect(field.last);
      final kbTop = size.height - kb;
      // ignore: avoid_print
      print('input $r, keyboard top $kbTop, errors $errors');
      FlutterError.onError = old;
      await tester.pumpWidget(const SizedBox());

      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'no RenderFlex overflow: $errors');
      expect(r.bottom, lessThanOrEqualTo(kbTop), reason: 'input $r must sit above the keyboard top $kbTop');
      expect(r.top, greaterThanOrEqualTo(0));
    });
  }
}

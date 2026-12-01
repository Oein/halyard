// A server whose name is a long cloud hostname: the server menu's share and
// alias items put the name inside one ellipsized Text, so the verb at the
// end ("연결…", "별칭 정하기…") is cut off and the item no longer says what it
// does.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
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

const _host = 'ip-172-31-22-118.ap-northeast-2.compute.internal';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: _host, url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

void main() {
  for (final (label, size, desktop) in [
    ('desktop 1280x800', const Size(1280, 800), true),
    ('desktop 1000x640', const Size(1000, 640), true),
    ('phone 390x844', const Size(390, 844), false),
  ]) {
    testWidgets('$label: a long server name does not cut the verb off the share and alias items', (tester) async {
      debugIsDesktop = desktop;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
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

      for (final verb in ['연결…', '별칭 정하기…']) {
        // Whatever Text carries the verb must show it whole.
        final texts = find.byWidgetPredicate((w) {
          if (w is! RichText) return false;
          final s = w.text.toPlainText();
          return s.endsWith(verb) && (verb != '연결…' || !s.contains('별칭'));
        });
        expect(texts, findsWidgets, reason: 'a menu item ending in "$verb"');
        for (final e in texts.evaluate()) {
          final para = e.renderObject! as RenderParagraph;
          expect(
            para.didExceedMaxLines,
            isFalse,
            reason: '"${para.text.toPlainText()}" is ellipsized, so "$verb" is cut off',
          );
        }
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}

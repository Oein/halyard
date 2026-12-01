// A busy session in a narrow desktop split pane (down to the 260px minimum)
// with bypass and ultracode on: the composer's bottom row (attach, mode,
// effort with its ultracode mark, stop, send) must not overflow, and the send
// and stop buttons must stay on screen and tappable.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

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
  for (final paneWidth in [260.0, 300.0, 340.0, 420.0]) {
    testWidgets('busy bypass+ultracode composer row fits a ${paneWidth.toInt()}px desktop pane', (tester) async {
      debugIsDesktop = true;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
      addTearDown(() => FlutterError.onError = old);

      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: paneWidth,
                child: SessionView(conn: conn, sessionId: 's', embedded: true),
              ),
            ),
          ),
        ),
      );
      conn
          .controller('s')
          .updateInfo(
            SessionInfo.fromJson({
              'id': 's',
              'state': 'working',
              'title': 'busy session',
              'cwd': '/home/u/p',
              'permissionMode': 'bypassPermissions',
              'model': 'claude-opus-4-1-20250805',
              'effort': 'high',
              'ultracode': true,
            }),
          );
      await tester.pump();
      await tester.pump();

      final seen = errors.toSet().toList();
      FlutterError.onError = old;

      expect(find.byTooltip('ultracode 켜짐'), findsOneWidget, reason: 'ultracode mark not shown');
      expect(find.byTooltip('중단 (Esc)'), findsOneWidget, reason: 'stop button not shown');
      // The mode button's own content row must fit inside the button. (The
      // session header has its own, separate overflow at 260px; this test is
      // about the composer's mode/effort buttons only.)
      final modeRow = find.descendant(of: find.byTooltip('권한 모드 (⇧Tab)'), matching: find.byType(Row)).first;
      final flex = tester.renderObject<RenderFlex>(modeRow);
      var need = 0.0;
      flex.visitChildren((c) => need += (c as RenderBox).size.width);
      expect(
        need,
        lessThanOrEqualTo(flex.size.width + 0.01),
        reason: 'mode button content needs $need px, has ${flex.size.width}; errors: $seen',
      );
      for (final t in ['보내기 (⏎)', '중단 (Esc)']) {
        final f = find.byTooltip(t);
        final r = tester.getRect(f);
        expect(r.right, lessThanOrEqualTo(paneWidth), reason: '$t at $r, pane is $paneWidth wide');
        expect(f.hitTestable(), findsOneWidget, reason: '$t is not tappable');
      }

      await tester.pumpWidget(const SizedBox());
    });
  }
}

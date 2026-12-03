// Runs the real app on a device (macOS, Windows, an iOS simulator) against
// a live sailboat: pairs, starts a scratch session, waits for Claude's reply,
// and uploads a screenshot of the chat to that session on the server.
//
//   flutter test integration_test/app_test.dart -d <device> \
//     --dart-define=RCL_TEST_LINK='rcl://pair?...'
//
// The link should come from `sailboat pair -uses N -ttl 2h` on a server whose
// claude is the fake from server/e2e (any prompt containing "demo" gets a
// scripted reply), so no Claude usage is spent.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';

const link = String.fromEnvironment('RCL_TEST_LINK');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('pairs, chats and shows the reply', skip: link.isEmpty, (tester) async {
    final app = await AppState.load();
    await app.setDeviceName('ci ${Platform.operatingSystem}');
    await app.pair(PairLink.parse(link));
    final shot = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: shot,
        child: RemoteClApp(state: app),
      ),
    );

    Future<void> until(String what, bool Function() done, {int seconds = 90}) async {
      for (var i = 0; i < seconds * 4; i++) {
        if (done()) return;
        await tester.pump(const Duration(milliseconds: 250));
      }
      fail('timed out waiting for $what (link status: ${app.conn?.status}, error: ${app.conn?.error})');
    }

    final conn = app.conn!;
    await until('connection', () => conn.status == LinkStatus.connected);

    final prompt = 'demo from ${Platform.operatingSystem}';
    // Unique, so earlier runs' sessions on the same server are not mistaken for this one.
    final title = 'CI ${Platform.operatingSystem} ${DateTime.now().millisecondsSinceEpoch}';
    final s = await conn.createSession(title: title, prompt: prompt);
    await until('session in the sidebar', () => find.text(title).evaluate().isNotEmpty);
    await tester.tap(find.text(title));
    await until('Claude\'s reply', () => find.textContaining('Fixed the pagination bug').evaluate().isNotEmpty);
    // The prompt bubble may be scrolled out of view; check the timeline.
    final evs = conn.controller(s.id).events;
    expect(
      evs.any((e) => e.kind == EventKind.user && e.text == prompt),
      isTrue,
      reason: [for (final e in evs) '${e.seq}:${e.kind}:${e.text.length > 30 ? e.text.substring(0, 30) : e.text}']
          .join(' | '),
    );
    expect(evs.any((e) => e.kind == EventKind.toolUse && e.toolName == 'TodoWrite'), isTrue);
    await tester.pump(const Duration(seconds: 1));

    // Leave a screenshot on the server, next to the session it shows.
    final boundary = shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 1);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await conn
        .controller(s.id)
        .upload(UploadSource.bytes('screenshot-${Platform.operatingSystem}.png', png!.buffer.asUint8List()));
    await conn.controller(s.id).kill();
  });
}

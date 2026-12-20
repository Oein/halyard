// Twenty photos picked at once: as each one finishes it becomes an
// attachment ahead of the uploads still waiting, so the one under way (the
// only chip with a progress ring and its percent) slides down past the
// capped, scrolling attachments row. While the input is read-only, waiting
// for the files, that progress must stay in view.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/session_controller.dart';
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
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

var _ids = 0;

void main() {
  for (final (name, size, kb, desktop) in [
    ('phone 390x844 +kb336', const Size(390, 844), 336.0, false),
    ('tablet 820x1180', const Size(820, 1180), 0.0, false),
    ('desktop 1280x800', const Size(1280, 800), 0.0, true),
  ]) {
    testWidgets('the upload under way stays in view after 12 of 20 photos are up: $name', (tester) async {
      debugIsDesktop = desktop;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: kb);
      addTearDown(() {
        debugIsDesktop = null;
        tester.view.reset();
      });
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      final id = 'h${_ids++}';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SessionView(conn: conn, sessionId: id, embedded: true),
          ),
        ),
      );
      final ctl = conn.controller(id);
      ctl.updateInfo(SessionInfo.fromJson({'title': 'session', 'state': 'idle', 'id': id}));
      await tester.pump();
      // What addUploads leaves after 12 of 20: those done are attachments,
      // the 13th is going up, the rest wait behind it.
      for (var i = 0; i < 12; i++) {
        ctl.attachments.add(('id$i', 'IMG_${4000 + i}.HEIC'));
      }
      for (var i = 12; i < 20; i++) {
        final job = UploadJob(UploadSource.bytes('IMG_${4000 + i}.HEIC', Uint8List(1)));
        if (i == 12) job.progress.value = 0.42;
        ctl.uploads.add(job);
      }
      ctl.updateInfo(ctl.info!);
      await tester.pump();
      await tester.pump();

      // The attachments' own row: the header's pills are a Wrap too.
      final row = find.ancestor(of: find.byTooltip('올리기 취소').first, matching: find.byType(Wrap));
      final ring = find.descendant(of: row, matching: find.byType(CircularProgressIndicator));
      expect(ring, findsOneWidget);
      final percent = find.text('42%');
      expect(percent, findsOneWidget);
      final viewport = tester.getRect(
        find.ancestor(of: row, matching: find.byType(Scrollable)).first,
      );
      final r = tester.getRect(ring);
      final t = tester.getRect(percent);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));

      bool inView(Rect x) => x.top >= viewport.top - 0.5 && x.bottom <= viewport.bottom + 0.5;
      expect(inView(r), isTrue, reason: 'progress ring $r is outside the visible row $viewport');
      expect(inView(t), isTrue, reason: 'percent $t is outside the visible row $viewport');
    });
  }
}

// Twenty files queued to go up each show a chip with its own × ('올리기 취소').
// Tapping the × on one file's chip must drop that file only, not the whole
// batch of nineteen others.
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
    ('desktop 1280x800', const Size(1280, 800), 0.0, true),
  ]) {
    testWidgets('one chip\'s cancel drops that file only, of 20 queued: $name', (tester) async {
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
      final id = 'c${_ids++}';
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
      final jobs = [for (var i = 0; i < 20; i++) UploadJob(UploadSource.bytes('file-$i.png', Uint8List(1)))];
      jobs.first.progress.value = 0.3;
      ctl.uploads.addAll(jobs);
      ctl.updateInfo(ctl.info!);
      await tester.pump();
      await tester.pump();

      final cancels = find.byTooltip('올리기 취소');
      expect(cancels, findsNWidgets(20));
      // The × on the chip of file-1 (second in the queue, a waiting one).
      final chipCancel = cancels.at(1);
      await tester.ensureVisible(chipCancel);
      await tester.pump();
      await tester.tap(chipCancel);
      await tester.pump();

      final left = [for (final j in ctl.uploads) j.name];
      final cancelled = [
        for (final j in jobs)
          if (j.cancelled) j.name,
      ];
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));

      expect(cancelled, ['file-1.png'], reason: 'tapping file-1\'s × cancelled $cancelled');
      expect(left.length, 19, reason: 'tapping one chip\'s × left only $left');
    });
  }
}

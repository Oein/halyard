// On a phone the attachments row holds file chips and upload chips side by
// side: they should be one height, so a mixed row lines up, and the row's
// height cap should show whole rows rather than one row and a sliver.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/session_controller.dart';
import 'package:remote_cl/ui/attachments.dart';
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
  testWidgets('phone: file chips and upload chips share one height in the attachments row', (tester) async {
    debugIsDesktop = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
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
    for (var i = 0; i < 6; i++) {
      ctl.attachments.add(('id$i', 'f$i.png'));
    }
    final job = UploadJob(UploadSource.bytes('u.mov', Uint8List(1)));
    job.progress.value = 0.4;
    ctl.uploads.add(job);
    ctl.updateInfo(ctl.info!);
    await tester.pump();
    await tester.pump();

    final file = tester.getRect(find.byType(FileChip).first);
    final fileVisual = tester.getRect(
      find.descendant(of: find.byType(FileChip).first, matching: find.byType(Material)).first,
    );
    final cancel = find.byTooltip('올리기 취소');
    final upload = tester.getRect(
      find.ancestor(of: cancel, matching: find.byWidgetPredicate((w) => w is Container && w.decoration != null)).first,
    );
    // The attachments' own scroll (the view has others: the header's pills,
    // the input's backstop).
    final cap = tester.getRect(
      find.ancestor(of: find.byType(Wrap).first, matching: find.byType(SingleChildScrollView)).first,
    );
    // ignore: avoid_print
    print('file=$file fileVisual=$fileVisual upload=$upload cap=${cap.height}');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));

    expect(
      file.height,
      moreOrLessEquals(upload.height, epsilon: 0.5),
      reason: 'file chip ${file.height}px tall, upload chip ${upload.height}px: an uneven row',
    );
    final rows = (cap.height + 6) / (file.height + 6);
    expect(
      rows,
      greaterThanOrEqualTo(1.5),
      reason: 'the ${cap.height}px cap shows only ${rows.toStringAsFixed(2)} rows of ${file.height}px chips',
    );
  });
}

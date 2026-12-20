// An upload with a long file name and its progress showing must fit the
// attachments row on a narrow phone: no overflow, and its cancel button
// wholly inside the composer.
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
  for (final (name, size, kb) in [
    ('phone 320x568', const Size(320, 568), 0.0),
    ('phone 320x568 +kb253', const Size(320, 568), 253.0),
  ]) {
    testWidgets('an upload with progress and a long name fits: $name', (tester) async {
      debugIsDesktop = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: kb);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        final where = RegExp(r'lib/ui/[a-z_]+\.dart:\d+').firstMatch(d.toString())?.group(0) ?? '?';
        errors.add('${d.exceptionAsString().split('\n').first} @ $where');
      };
      addTearDown(() {
        FlutterError.onError = old;
        debugIsDesktop = null;
        tester.view.reset();
      });
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      final id = 'u${_ids++}';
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
      final job = UploadJob(UploadSource.bytes('${'long-name-' * 20}.mov', Uint8List(1)));
      job.progress.value = 0.42;
      ctl.uploads.add(job);
      ctl.updateInfo(ctl.info!);
      await tester.pump();
      await tester.pump();

      final cancel = find.byTooltip('올리기 취소');
      expect(cancel, findsOneWidget);
      final wrap = tester.getRect(find.ancestor(of: cancel, matching: find.byType(Wrap)));
      final c = tester.getRect(cancel);
      FlutterError.onError = old;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));

      expect(errors.where((e) => e.contains('on the right')), isEmpty, reason: 'upload chip overflows: $errors');
      expect(c.right, lessThanOrEqualTo(wrap.right + 0.5), reason: 'cancel $c clipped by the row $wrap');
      expect(c.right, lessThanOrEqualTo(size.width + 0.5), reason: 'cancel $c off the screen');
    });
  }
}

// On the smallest desktop window (1000x640) with the session's shell panel
// open (320px), the composer keeps a fixed ten-line input and a 112px
// attachment strip whatever height is left. With 20 attachments and a
// 50-line input, the composer is taller than the conversation's column: the
// column overflows and the send button falls under the shell panel.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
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
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

var _ids = 0;

late void Function() _restore;

Future<(List<String>, SessionController)> _pump(WidgetTester tester, Size size) async {
  final errors = <String>[];
  debugIsDesktop = true;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  final id = 'shell${_ids++}';
  final old = FlutterError.onError;
  FlutterError.onError = (d) {
    final where = RegExp(r'lib/ui/[a-z_]+\.dart:\d+').firstMatch(d.toString())?.group(0) ?? '?';
    errors.add('${d.exceptionAsString().split('\n').first} @ $where');
  };
  _restore = () {
    FlutterError.onError = old;
    debugIsDesktop = null;
  };
  addTearDown(() {
    _restore();
    tester.view.reset();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SessionView(conn: conn, sessionId: id, embedded: true, shellOpen: true),
      ),
    ),
  );
  final ctl = conn.controller(id);
  ctl.updateInfo(SessionInfo.fromJson({'title': 'session', 'state': 'idle', 'id': id}));
  await tester.pump();
  await tester.pump();
  return (errors, ctl);
}

Future<void> _done(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 2));
}

void main() {
  for (final size in [const Size(1000, 640)]) {
    final name = '${size.width.toInt()}x${size.height.toInt()}';

    testWidgets('shell panel open, 20 attachments, 50-line input: no overflow, send on screen ($name)', (tester) async {
      final (errors, ctl) = await _pump(tester, size);
      for (var i = 0; i < 20; i++) {
        ctl.attachments.add(('id$i', 'file-$i.png'));
      }
      ctl.updateInfo(ctl.info!);
      await tester.pump();
      await tester.enterText(find.byType(TextField).last, List.generate(50, (i) => 'line $i').join('\n'));
      await tester.pump();
      await tester.pump();

      final send = find.byIcon(Icons.send_rounded);
      final built = send.evaluate().length;
      // The shell panel sits below the conversation; the send button must be
      // above it, and tappable.
      final shellTop = size.height - 320;
      final r = built == 1 ? tester.getRect(send) : Rect.zero;
      final hit = send.hitTestable().evaluate().length;
      await _done(tester);
      _restore();
      // ignore: avoid_print
      print('send $r, shell top $shellTop, hit $hit, errors ${errors.toSet()}');
      expect(built, 1);
      expect(errors.where((e) => e.contains('overflowed')).toList(), isEmpty);
      expect(r.bottom, lessThanOrEqualTo(shellTop + 0.5), reason: 'send button $r is under the shell panel');
      expect(hit, 1, reason: 'send button is not hit-testable');
    });

    testWidgets('shell panel open, 50-line input, no attachments: no overflow ($name)', (tester) async {
      final (errors, _) = await _pump(tester, size);
      await tester.enterText(find.byType(TextField).last, List.generate(50, (i) => 'line $i').join('\n'));
      await tester.pump();
      await tester.pump();
      final hit = find.byIcon(Icons.send_rounded).hitTestable().evaluate().length;
      await _done(tester);
      _restore();
      // ignore: avoid_print
      print('hit $hit, errors ${errors.toSet()}');
      expect(errors.where((e) => e.contains('overflowed')).toList(), isEmpty);
      expect(hit, 1, reason: 'send button is not hit-testable');
    });
  }
}

// A phone in landscape with the keyboard up leaves about 190px for the
// session view. The composer (non-compact paddings, two lines at least,
// because compact is decided by width alone) plus the header take more than
// that: the column overflows and the send button sits under the keyboard,
// even with an empty input.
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

/// What the test saw: the errors Flutter reported, and where the send button is.
class _Seen {
  final errors = <String>[];
  Rect? send;
  bool sendHittable = false;
  bool chip = false;
}

/// Pumps the session view, measures, takes the widget down and puts
/// FlutterError.onError back before anything is expected.
Future<_Seen> _see(
  WidgetTester tester,
  Size size,
  double keyboard, {
  required bool embedded,
  Map<String, dynamic> info = const {'state': 'idle'},
}) async {
  final seen = _Seen();
  debugIsDesktop = false;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(() {
    debugIsDesktop = null;
    tester.view.reset();
  });
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  final id = 'short${_ids++}';
  final old = FlutterError.onError;
  FlutterError.onError = (d) => seen.errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: id, embedded: embedded),
        ),
      ),
    );
    final SessionController ctl = conn.controller(id);
    ctl.updateInfo(SessionInfo.fromJson({'title': 'session', ...info, 'id': id}));
    await tester.pump();
    await tester.pump();
    final send = find.byIcon(Icons.send_rounded);
    if (send.evaluate().isNotEmpty) seen.send = tester.getRect(send.first);
    seen.sendHittable = send.hitTestable().evaluate().isNotEmpty;
    seen.chip = find.byType(ActionChip).evaluate().isNotEmpty;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    FlutterError.onError = old;
  }
  return seen;
}

void _expectSendAboveKeyboard(_Seen seen, Size size, double keyboard) {
  expect(seen.send, isNotNull, reason: 'no send button');
  expect(
    seen.send!.bottom,
    lessThanOrEqualTo(size.height - keyboard + 0.5),
    reason: 'send button ${seen.send} is under the keyboard (top ${size.height - keyboard})',
  );
  expect(seen.sendHittable, isTrue, reason: 'send button is not hit-testable');
}

void main() {
  for (final (size, kb) in [(const Size(844, 390), 200.0), (const Size(852, 393), 200.0)]) {
    for (final embedded in [true, false]) {
      final name = '${size.width.toInt()}x${size.height.toInt()} +kb${kb.toInt()} ${embedded ? 'header' : 'app bar'}';

      testWidgets('landscape phone with the keyboard, empty input: no overflow, send on screen ($name)', (
        tester,
      ) async {
        final seen = await _see(tester, size, kb, embedded: embedded);
        expect(seen.errors.where((e) => e.contains('overflowed')), isEmpty);
        _expectSendAboveKeyboard(seen, size, kb);
      });

      testWidgets('landscape phone with the keyboard and a suggestion chip: send on screen ($name)', (tester) async {
        final seen = await _see(
          tester,
          size,
          kb,
          embedded: embedded,
          info: const {'state': 'idle', 'suggestion': 'Run the tests and fix what fails'},
        );
        expect(seen.chip, isTrue, reason: 'no suggestion chip');
        expect(seen.errors.where((e) => e.contains('overflowed')), isEmpty);
        _expectSendAboveKeyboard(seen, size, kb);
      });
    }
  }
}

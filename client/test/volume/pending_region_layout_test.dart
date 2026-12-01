// The pending-request region above the composer: as tall as its cards (no
// empty band under a short one), the oldest request shown with the rest
// folded behind "다른 요청 N개 더 보기", and each card's actions pinned
// below its scrolling body.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/permission_card.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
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

PermissionRequest _bash(String id, String command, int sec) => PermissionRequest(
  sessionId: 's',
  requestId: id,
  kind: 'tool',
  toolName: 'Bash',
  input: {'command': command},
  createdAt: DateTime(2026, 1, 1, 0, 0, sec),
);

Future<List<String>> _pump(WidgetTester tester, List<PermissionRequest> reqs, {bool phone = false}) async {
  debugIsDesktop = !phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 800);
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
      home: phone
          ? SessionView(conn: conn, sessionId: 's')
          : Scaffold(
              body: SessionView(conn: conn, sessionId: 's', embedded: true),
            ),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  for (final r in reqs) {
    ctl.addPending(r);
  }
  await tester.pump();
  await tester.pump();
  return errors;
}

void main() {
  final huge = [for (var i = 0; i < 300; i++) 'echo "line $i"'].join('\n');

  testWidgets('a short card sits right on the composer, with no empty band', (tester) async {
    final errors = await _pump(tester, [_bash('r1', 'ls', 1)]);
    final card = tester.getRect(find.byType(PermissionCard));
    final composer = tester.getRect(find.byKey(const ValueKey('composer')));
    final bottom = card.bottom;
    await tester.pumpWidget(const SizedBox());
    expect(errors, isEmpty);
    expect(card.height, lessThan(200), reason: 'a one-line command makes a short card');
    expect(composer.top - bottom, lessThan(1), reason: 'card bottom $bottom, composer top ${composer.top}');
  });

  testWidgets('the oldest request shows; the rest fold behind one row that opens and closes', (tester) async {
    final errors = await _pump(tester, [_bash('r2', 'echo two', 2), _bash('r1', huge, 1), _bash('r3', 'echo 3', 3)]);
    expect(find.byType(PermissionCard), findsOneWidget);
    // The oldest (r1) comes first, whatever order they arrived in.
    expect(find.textContaining('line 0', findRichText: true), findsWidgets);
    final more = find.text('다른 요청 2개 더 보기');
    expect(more.hitTestable(), findsOneWidget);
    await tester.tap(more);
    await tester.pump();
    expect(find.byType(PermissionCard), findsNWidgets(3));
    final composer = tester.getRect(find.byKey(const ValueKey('composer')));
    expect(composer.bottom, lessThanOrEqualTo(800.5));
    await tester.tap(find.text('접기'));
    await tester.pump();
    expect(find.byType(PermissionCard), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(errors, isEmpty);
  });

  testWidgets('a long command scrolls under the card\'s pinned buttons @ phone', (tester) async {
    final errors = await _pump(tester, [_bash('r1', huge, 1)], phone: true);
    final allow = find.text('허용');
    final before = tester.getRect(allow);
    final box = find.ancestor(of: find.byType(ToolInputView), matching: find.byType(SingleChildScrollView)).first;
    await tester.drag(box, const Offset(0, -600));
    await tester.pump();
    final after = tester.getRect(allow);
    final hit = allow.hitTestable().evaluate().isNotEmpty;
    await tester.pumpWidget(const SizedBox());
    expect(errors, isEmpty);
    expect(after, before, reason: 'the buttons stay where they were while the command scrolls');
    expect(hit, isTrue);
  });
}

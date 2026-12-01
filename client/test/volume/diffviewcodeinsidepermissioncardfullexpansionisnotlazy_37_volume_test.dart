// A permission request for an Edit replacing 5000 lines with 5000 others (a
// 10000-row diff). The card's box is capped at 240px and DiffView is cut to
// 60 rows, but tapping "N줄 모두 보기" builds every row at once: one
// Container+Text per row in a Column under IntrinsicWidth, inside a plain
// SingleChildScrollView. Nothing is lazy, so the frame after the tap, and each
// rebuild of the card while it stays open, pays for all 10000 rows although
// the box shows about a dozen.
//
// (Write's _Code with 10000 lines measured fine here: one Text, 175ms for the
// tap frame and no extra cost per rebuild, so only the diff is tested.)
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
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

const _n = 10000;

PermissionRequest _req(String tool) => PermissionRequest(
  sessionId: 's',
  requestId: 'r1',
  kind: 'tool',
  toolName: tool,
  input: switch (tool) {
    'Edit' => {
      'file_path': '/a/b.dart',
      'old_string': [for (var i = 0; i < _n ~/ 2; i++) 'final oldValue$i = compute($i);'].join('\n'),
      'new_string': [for (var i = 0; i < _n ~/ 2; i++) 'final newValue$i = compute($i) + 1;'].join('\n'),
    },
    _ => {
      'file_path': '/a/b.json',
      'content': [for (var i = 0; i < _n; i++) '  {"id": $i, "name": "item number $i", "ok": true},'].join('\n'),
    },
  },
);

Future<_Conn> _pump(WidgetTester tester, PermissionRequest req, List<String> errors) async {
  debugIsDesktop = true;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  final view = SessionView(conn: conn, sessionId: 's', embedded: true);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: view),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  ctl.addPending(req);
  await tester.pump();
  await tester.pump();
  return conn;
}

void main() {
  testWidgets('Edit with a $_n-row diff: "모두 보기" stays cheap in the 240px box', (tester) async {
    final errors = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
    late int cutRebuild, tap, allRebuild, rows;
    late bool allowHit, expanded;
    try {
      final req = _req('Edit');
      final conn = await _pump(tester, req, errors);
      final ctl = conn.controller('s');
      final more = find.textContaining('줄 모두 보기');
      expect(more, findsOneWidget);
      // Anything that rebuilds the card: here, the same request again.
      Future<int> rebuild() async {
        final sw = Stopwatch()..start();
        for (var i = 0; i < 5; i++) {
          ctl.addPending(req);
          await tester.pump();
        }
        return sw.elapsedMilliseconds ~/ 5;
      }

      cutRebuild = await rebuild();
      // The toggle sits under the cut rows, inside the 240px box.
      await tester.ensureVisible(more);
      await tester.pump();
      final sw = Stopwatch()..start();
      await tester.tap(more);
      await tester.pump();
      tap = sw.elapsedMilliseconds;
      expanded = find.text('접기', skipOffstage: false).evaluate().isNotEmpty;
      rows = find
          .descendant(of: find.byType(ToolInputView), matching: find.byType(Text), skipOffstage: false)
          .evaluate()
          .length;
      allRebuild = await rebuild();
      allowHit = find.text('허용').hitTestable().evaluate().isNotEmpty;
      // ignore: avoid_print
      print(
        '[Edit $_n rows] cut rebuild ${cutRebuild}ms, tap frame ${tap}ms, expanded rebuild ${allRebuild}ms, '
        'Text widgets built $rows, allow hit=$allowHit, errors=${errors.toSet()}',
      );
    } finally {
      FlutterError.onError = old;
    }
    await tester.pumpWidget(const SizedBox());
    expect(errors, isEmpty);
    expect(expanded, isTrue, reason: 'the toggle was tapped');
    expect(allowHit, isTrue);
    expect(tap, lessThan(1000), reason: 'the frame after "모두 보기" builds and lays out all $_n rows');
    expect(
      allRebuild,
      lessThan(100),
      reason: 'each rebuild of the open card builds all $_n rows again (cut: ${cutRebuild}ms, Text widgets: $rows)',
    );
  });
}

// The session's shell panel in a narrow split pane (260px, the split's
// minimum) on a desktop window. Its title bar's title ('셸 · <shell path>')
// is not flexible: with the icon, the add / end / close buttons and, from
// two shells on, the 150px shell list beside it, the bar's Row has less
// room than the title alone needs and overflows.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

var _shellIds = 0;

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
    if (method == 'shell.open') {
      return <String, dynamic>{
        'id': 'sh${_shellIds++}',
        'shell': '/opt/homebrew/bin/fish',
        'cwd': '/Users/someone/projects/a-rather-long-project-name/packages/app',
      };
    }
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

var _ids = 0;

Future<void> _run(WidgetTester tester, {required double paneWidth, required int shells}) async {
  final errors = <String>[];
  debugIsDesktop = true;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  final id = 'narrow${_ids++}';
  final old = FlutterError.onError;
  FlutterError.onError = (d) {
    final where = RegExp(r'lib/ui/[a-z_]+\.dart:\d+').firstMatch(d.toString())?.group(0) ?? '?';
    errors.add('${d.exceptionAsString().split('\n').first} @ $where');
  };
  void restore() {
    FlutterError.onError = old;
    debugIsDesktop = null;
  }

  addTearDown(() {
    restore();
    tester.view.reset();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // The other split pane takes the rest; this one is at the minimum.
            const Expanded(child: SizedBox()),
            SizedBox(
              width: paneWidth,
              child: SessionView(conn: conn, sessionId: id, embedded: true, shellOpen: true, onCloseShell: () {}),
            ),
          ],
        ),
      ),
    ),
  );
  final ctl = conn.controller(id);
  ctl.updateInfo(
    SessionInfo.fromJson({'title': 'session', 'state': 'idle', 'id': id, 'cwd': '/Users/someone/projects/x'}),
  );
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
  // More shells, as with the bar's "+".
  while (conn.sessionShellsOf(id).length < shells) {
    await conn.newSessionShell(id, '/Users/someone/projects/x');
    await tester.pump();
  }
  await tester.pump();
  await tester.pump();

  final title = find.textContaining('셸 · /opt/homebrew/bin/fish');
  final built = title.evaluate().length;
  final closeBtn = find.byTooltip('터미널 닫기');
  final closeHit = closeBtn.hitTestable().evaluate().length;
  final closeRect = closeBtn.evaluate().isEmpty ? Rect.zero : tester.getRect(closeBtn.first);
  final paneRight = 1280.0;
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 2));
  restore();
  // ignore: avoid_print
  print('pane $paneWidth, shells $shells: title $built, close $closeRect hit $closeHit, errors ${errors.toSet()}');
  expect(built, 1, reason: 'shell panel title bar not built');
  expect(errors.where((e) => e.contains('overflowed')).toList(), isEmpty);
  expect(closeHit, greaterThanOrEqualTo(1), reason: 'the panel close button is not hit-testable');
  expect(closeRect.right, lessThanOrEqualTo(paneRight + 0.5));
}

void main() {
  testWidgets('shell panel title bar, 260px pane, one shell: no overflow', (tester) async {
    await _run(tester, paneWidth: 260, shells: 1);
  });

  testWidgets('shell panel title bar, 260px pane, two shells with the list beside: no overflow', (tester) async {
    await _run(tester, paneWidth: 260, shells: 2);
  });

  testWidgets('shell panel title bar, 400px pane, two shells with the list beside: no overflow', (tester) async {
    await _run(tester, paneWidth: 400, shells: 2);
  });
}

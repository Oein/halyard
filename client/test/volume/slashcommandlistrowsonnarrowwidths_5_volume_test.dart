// The / list's rows with long plugin skill names and argument hints, on narrow
// widths: the row must not overflow and its marks must stay on screen.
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

// Realistic plugin skills: names as plugin:skill, hints as Claude Code reports them.
const commands = [
  {
    'name': 'pr-review-toolkit:review-pr',
    'description': 'Comprehensive PR review using specialized agents',
    'hint': '[review-aspects]',
    'source': 'plugin',
  },
  {
    'name': 'superpowers:writing-plans',
    'description': 'Write an implementation plan',
    'hint': '<feature description>',
    'source': 'plugin',
  },
  {
    'name': 'commit-commands:commit-push-pr',
    'description': 'Commit, push, and open a PR',
    'hint': '[message]',
    'source': 'plugin',
  },
  {'name': 'model', 'description': '모델을 보거나 바꿉니다', 'terminal': true},
];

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
    if (method == 'session.commands') return commands;
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

class Setup {
  const Setup(this.name, this.size, {this.keyboard = 0, this.desktop = false, this.pane});
  final String name;
  final Size size;
  final double keyboard;
  final bool desktop;
  final double? pane;
}

const setups = [
  Setup('phone 390x844 +kb336', Size(390, 844), keyboard: 336),
  Setup('phone 320x568', Size(320, 568)),
  Setup('desktop 1280x800 pane 260', Size(1280, 800), desktop: true, pane: 260),
  Setup('desktop 1000x640', Size(1000, 640), desktop: true),
];

var _ids = 0;

void main() {
  for (final s in setups) {
    testWidgets('/ list rows with long plugin names and hints fit: ${s.name}', (tester) async {
      debugIsDesktop = s.desktop;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = s.size;
      tester.view.viewInsets = FakeViewPadding(bottom: s.keyboard);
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
      final id = 'slash${_ids++}';
      Widget view = SessionView(conn: conn, sessionId: id, embedded: true);
      if (s.pane != null) {
        view = Row(
          children: [
            SizedBox(width: s.pane, child: view),
            const Expanded(child: SizedBox()),
          ],
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(body: view),
        ),
      );
      conn.controller(id).updateInfo(SessionInfo.fromJson({'id': id, 'state': 'idle', 'title': 'session'}));
      await tester.pump();
      await tester.pump();
      final field = find.byType(TextField).last;
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, '/');
      await tester.pump();
      await tester.pump();
      expect(find.text('/pr-review-toolkit:review-pr'), findsOneWidget);

      // The source pill of the first row is wholly inside its row and the screen.
      final rowFinder = find.ancestor(of: find.text('/pr-review-toolkit:review-pr'), matching: find.byType(Row)).first;
      final row = tester.getRect(rowFinder);
      final pill = tester.getRect(find.descendant(of: rowFinder, matching: find.text('플러그인')).first);
      final notes =
          'row ${row.left.toStringAsFixed(0)}..${row.right.toStringAsFixed(0)}, '
          'pill ${pill.left.toStringAsFixed(0)}..${pill.right.toStringAsFixed(0)}';
      // ignore: avoid_print
      print(
        'VOLUME [slash rows] ${s.name}: ${errors.isEmpty ? 'no errors' : 'ERRORS ${errors.toSet().join(' | ')}'}; $notes',
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      FlutterError.onError = old;

      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'rows overflow on ${s.name}');
      expect(pill.right, lessThanOrEqualTo(row.right + 0.5), reason: 'source pill clipped on ${s.name}');
    });
  }
}

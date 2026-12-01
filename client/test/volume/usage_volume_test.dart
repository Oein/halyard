// The usage footer and its panel with many agents and limits.
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage.dart';

const _agents = ['claude', 'codex', 'gemini', 'antigravity', 'copilot', 'grok', 'cursor', 'opencode'];

List<AgentUsage> _usage({int agents = 8, int windows = 4, String label = ''}) => [
  for (var a = 0; a < agents; a++)
    AgentUsage.fromJson({
      'agent': _agents[a % _agents.length],
      'plan': 'enterprise-unlimited-plan',
      'windows': [
        for (var w = 0; w < windows; w++)
          {
            'minutes': [300, 10080, 60, 43200][w % 4],
            'usedPercent': 10.0 * (w + a),
            'label': label,
            'resetsAt': DateTime.now().add(Duration(hours: w + 1)).toUtc().toIso8601String(),
          },
      ],
    }),
];

Future<ServerConn> _conn(WidgetTester tester) async {
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  return ServerConn(
    profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
    identity: key,
    deviceName: 't',
    onProfileChanged: () async {},
  );
}

void main() {
  for (final (name, size, sidebar) in [
    ('phone', const Size(390, 844), 390.0),
    ('desktop', const Size(1280, 800), 260.0),
    ('small desktop', const Size(1000, 640), 240.0),
  ]) {
    testWidgets('usage panel with 8 agents x 4 limits on $name', (tester) async {
      final conn = await _conn(tester);
      conn.usage = _usage();
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        errors.add(d.exceptionAsString().split("\n").first);
        if (const bool.fromEnvironment("V")) debugPrint(d.toString());
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomLeft,
              child: SizedBox(
                width: sidebar,
                child: UsageFooter(conn: conn),
              ),
            ),
          ),
        ),
      );
      // ignore: avoid_print
      print('$name footer errors: $errors');
      errors.clear();
      final footer = find.byType(UsageFooter);
      final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await g.addPointer(location: tester.getCenter(footer));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      // Hover the last row so the detail shows too.
      final rows = find.byIcon(Icons.chevron_right);
      if (rows.evaluate().isNotEmpty) {
        final c = tester.getCenter(rows.first);
        if (c.dy >= 0) {
          await g.moveTo(c);
          await tester.pump();
        }
      }
      FlutterError.onError = old;
      final title = find.text('사용량');
      final top = title.evaluate().isEmpty ? null : tester.getTopLeft(title).dy;
      // ignore: avoid_print
      print('$name panel errors: $errors; "사용량" header top at $top (negative = off the top of the screen)');
      await g.removePointer();
      await tester.pumpWidget(const SizedBox());
      await tester.binding.setSurfaceSize(null);
    });
  }

  testWidgets('a long limit label in the panel row and the detail', (tester) async {
    final conn = await _conn(tester);
    conn.usage = _usage(agents: 1, windows: 2, label: 'Gemini 2.5 Pro Experimental Preview Model');
    await tester.binding.setSurfaceSize(const Size(390, 844));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final errors = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (d) {
      errors.add(d.exceptionAsString().split("\n").first);
      if (const bool.fromEnvironment("V")) debugPrint(d.toString());
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: SizedBox(width: 390, child: UsageFooter(conn: conn)),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(UsageFooter));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byIcon(Icons.chevron_right).first);
    await tester.pump();
    FlutterError.onError = old;
    // ignore: avoid_print
    print('long label errors: $errors');
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });
}

// The usage panel with an antigravity group whose name is long: the row's
// limit chips and the detail's limit rows must not overflow on a phone.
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

Map<String, Object?> _w(int minutes, double used, {String label = ''}) => {
  'minutes': minutes,
  'usedPercent': used,
  'label': label,
  'resetsAt': DateTime.now().add(const Duration(hours: 3)).toUtc().toIso8601String(),
};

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
  for (final label in ['Gemini 2.5 Pro Experimental Preview Model', 'Claude Sonnet·Claude Opus·GPT-OSS 120B Medium']) {
    for (final (name, size, sidebar) in [
      ('phone', const Size(390, 844), 320.0),
      ('desktop', const Size(1280, 800), 260.0),
    ]) {
      testWidgets('long antigravity label "$label" does not overflow the usage panel on $name', (tester) async {
        final conn = await _conn(tester);
        conn.usage = [
          AgentUsage.fromJson({
            'agent': 'claude',
            'plan': 'max',
            'windows': [_w(300, 40), _w(10080, 70)],
          }),
          AgentUsage.fromJson({
            'agent': 'antigravity',
            'windows': [_w(10080, 30, label: label), _w(300, 12, label: label)],
          }),
        ];
        await tester.binding.setSurfaceSize(size);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final errors = <FlutterErrorDetails>[];
        final old = FlutterError.onError;
        FlutterError.onError = errors.add;
        addTearDown(() => FlutterError.onError = old);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomLeft,
                child: SizedBox(
                  width: sidebar,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      UsageFooter(conn: conn),
                      const SizedBox(height: 36),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await g.addPointer(location: tester.getCenter(find.byType(UsageFooter)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await g.moveTo(tester.getCenter(find.byIcon(Icons.chevron_right).last));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await g.removePointer();
        FlutterError.onError = old;
        final overflows = [
          for (final e in errors)
            if (e.exceptionAsString().contains('overflowed')) e.exceptionAsString().split('\n').first,
        ];
        expect(overflows, isEmpty, reason: 'the usage panel overflows with a long limit label');
        expect(find.textContaining(label), findsWidgets, reason: 'the panel and the detail are open');
        await tester.pumpWidget(const SizedBox());
        await tester.binding.setSurfaceSize(null);
      });
    }
  }
}

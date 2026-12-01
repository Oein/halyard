// Candidate 27: pending cards in the terminal view (session_view.dart _terminalView).
// A session shown as its terminal (an agent with no chat, or Claude Code
// switched to its terminal view) with pending permission requests above it:
// the cards must leave the terminal room to show and to type into.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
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

class _Device {
  const _Device(this.name, this.size, {this.inset = 0, this.phone = false});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
}

const _devices = [
  _Device('small phone', Size(320, 568), phone: true),
  _Device('phone', Size(390, 844), phone: true),
  _Device('phone+kb', Size(390, 844), inset: 336, phone: true),
  _Device('tablet', Size(820, 1180)),
  _Device('desktop', Size(1280, 800)),
  _Device('small desktop', Size(1000, 640)),
];

PermissionRequest _bash(String id, String command) => PermissionRequest(
  sessionId: 's',
  requestId: id,
  kind: 'tool',
  toolName: 'Bash',
  input: {'command': command},
  createdAt: DateTime(2026, 1, 1, 0, 0, int.parse(id.replaceAll(RegExp(r'\D'), '0'))),
);

void main() {
  final hugeBash = [for (var i = 0; i < 400; i++) 'echo "line $i ${'x' * 120}"'].join('\n');

  for (final n in [1, 2])
    for (final d in _devices) {
      testWidgets('[27] terminal view with $n big pending card(s) keeps the terminal @ ${d.name}', (tester) async {
        debugIsDesktop = !d.phone;
        addTearDown(() => debugIsDesktop = null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = d.size;
        tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
        if (d.phone) {
          tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
          tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
        }
        addTearDown(tester.view.reset);
        final errors = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);

        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final conn = _Conn(key);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: d.phone
                ? SessionView(conn: conn, sessionId: 's')
                : Scaffold(
                    body: SessionView(conn: conn, sessionId: 's', embedded: true),
                  ),
          ),
        );
        final ctl = conn.controller('s');
        // An agent whose sessions have no chat: shown as its terminal.
        ctl.updateInfo(
          SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'agent': 'gemini', 'chat': false}),
        );
        ctl.addPending(_bash('r1', hugeBash));
        if (n > 1) ctl.addPending(_bash('r2', hugeBash));
        await tester.pump();
        await tester.pump();

        final hit = find.text('허용').hitTestable().evaluate().length;
        final built = find.byType(TerminalPanel).evaluate().length;
        final term = tester.getRect(find.byType(TerminalPanel));
        final visible = d.size.height - d.inset;
        await tester.pumpWidget(const SizedBox());
        FlutterError.onError = old;
        // ignore: avoid_print
        print('[$n @ ${d.name}] errors=${errors.toSet().toList()} terminal h=${term.height.toStringAsFixed(0)}');
        expect(built, 1);
        expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'no RenderFlex overflow');
        // The terminal keeps a usable share of what is visible.
        expect(term.height, greaterThanOrEqualTo(visible * 0.25), reason: 'terminal collapsed to ${term.height}');
        // The first approve button is reachable.
        expect(hit, greaterThan(0), reason: 'no hit-testable 허용 button');
      });
    }
}

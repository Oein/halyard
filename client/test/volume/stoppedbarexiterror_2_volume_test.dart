// A session whose agent exited with a long error (a panic with a stack
// trace): the stopped bar must stay bounded, nothing may overflow, and the
// resume button must stay on screen and tappable on every device size.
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
  _Device('phone', Size(390, 844), phone: true),
  _Device('phone+kb', Size(390, 844), inset: 336, phone: true),
  _Device('tablet', Size(820, 1180)),
  _Device('desktop', Size(1280, 800)),
  _Device('small desktop', Size(1000, 640)),
];

void main() {
  final trace = [
    'panic: runtime error: invalid memory address or nil pointer dereference',
    for (var i = 0; i < 120; i++) 'goroutine $i [running]:\n\tmain.foo(0xc000${i}0)\n\t/src/main.go:${i + 10} +0x1d',
  ].join('\n');

  for (final d in _devices) {
    testWidgets('a long exit error keeps the stopped bar bounded @ ${d.name}', (tester) async {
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
      addTearDown(() => FlutterError.onError = old);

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
      conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'exited', 'exitError': trace}));
      await tester.pump();
      await tester.pump();

      final resume = find.text('재개');
      expect(resume, findsOneWidget);
      final r = tester.getRect(resume);
      final visibleBottom = d.size.height - d.inset;
      final errorsSeen = errors.toSet().toList();
      FlutterError.onError = old;

      expect(errorsSeen.where((e) => e.contains('overflowed')), isEmpty, reason: 'overflow: $errorsSeen');
      expect(r.bottom, lessThanOrEqualTo(visibleBottom), reason: 'resume button at $r, visible to $visibleBottom');
      expect(resume.hitTestable(), findsOneWidget, reason: 'resume button is not tappable');
      final bar = find.ancestor(of: resume, matching: find.byType(Container)).first;
      expect(tester.getRect(bar).height, lessThanOrEqualTo(d.size.height / 3), reason: 'stopped bar too tall');

      await tester.pumpWidget(const SizedBox());
    });
  }
}

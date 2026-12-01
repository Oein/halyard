// The empty / fresh session state (EmptyState) under volume: a long error
// from the server in its body, and a short timeline area on a small phone
// with the keyboard up. Nothing may overflow, and the worktree switch must
// stay on screen and tappable.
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

final _session = {'id': 's', 'state': 'new', 'projectId': 'p', 'cwd': '/src/app'};

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, this.subscribeError)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final String? subscribeError;
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'session.subscribe') {
      if (subscribeError != null) throw Exception(subscribeError);
      return {'session': _session, 'events': const []};
    }
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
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
  _Device('small phone+kb', Size(320, 568), inset: 253, phone: true),
  _Device('tablet', Size(820, 1180)),
  _Device('desktop', Size(1280, 800)),
  _Device('small desktop', Size(1000, 640)),
];

void main() {
  final longError = [
    'session.subscribe failed: transcript could not be read',
    for (var i = 0; i < 200; i++) '  at line $i: unexpected token in /root/.claude/projects/app/session-$i.jsonl',
  ].join('\n');

  for (final withError in [false, true]) {
    for (final d in _devices) {
      final label = withError ? 'a long error' : 'the fresh state';
      testWidgets('$label does not overflow the empty state @ ${d.name}', (tester) async {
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
        final conn = _Conn(key, withError ? longError : null);
        conn.projects = [
          Project.fromJson({'id': 'p', 'name': 'app', 'path': '/src/app', 'git': true}),
        ];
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
        if (withError) conn.controller('s').error = longError;
        conn.controller('s').updateInfo(SessionInfo.fromJson(_session));
        await tester.pump();
        await tester.pump();
        await tester.pump();

        final errorsSeen = errors.toSet().toList();
        FlutterError.onError = old;
        expect(find.byType(EmptyState), findsOneWidget);
        expect(errorsSeen.where((e) => e.contains('overflowed')), isEmpty, reason: 'overflow: $errorsSeen');

        final sw = find.byType(Switch);
        expect(sw, findsOneWidget);
        final r = tester.getRect(sw);
        final visibleBottom = d.size.height - d.inset;
        expect(r.bottom, lessThanOrEqualTo(visibleBottom), reason: 'worktree switch at $r, visible to $visibleBottom');
        expect(r.top, greaterThanOrEqualTo(0), reason: 'worktree switch at $r');
        expect(sw.hitTestable(), findsOneWidget, reason: 'worktree switch is not tappable');

        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}

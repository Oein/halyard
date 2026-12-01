// A terminal menu with a long title, a ~1000 character body and many options:
// only the options list is capped (320px); the title and body grow without
// limit, so the cancel button and options fall below the viewport.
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

void _view(WidgetTester tester, _Device d) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  }
  addTearDown(tester.view.reset);
}

class _Run {
  final errors = <String>[];
}

Future<_Run> _pump(
  WidgetTester tester,
  _Device d,
  List<PermissionRequest> reqs, {
  List<TimelineEvent> events = const [],
  Future<void> Function()? after,
}) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  _view(tester, d);
  final run = _Run();
  final old = FlutterError.onError;
  FlutterError.onError = (e) => run.errors.add(e.exceptionAsString().split('\n').first);
  addTearDown(() => FlutterError.onError = old);
  final conn = _Conn(_key);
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
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T' * 200}));
  if (events.isNotEmpty) ctl.addEvents(events);
  for (final r in reqs) {
    ctl.addPending(r);
  }
  await tester.pump();
  await tester.pump();
  if (after != null) await after();
  // Restore before any expect(), or a failing expect breaks the binding.
  FlutterError.onError = old;
  return run;
}

final _body = List.generate(
  10,
  (i) => 'Line $i of the explanation Claude Code printed above this choice, wrapped at the width.',
).join(' ');

final _title = 'Claude Code needs to decide how to continue with the long running migration ' * 3;

PermissionRequest _menu() => PermissionRequest(
  sessionId: 's',
  requestId: 'm1',
  kind: 'menu',
  input: {
    'title': _title,
    'body': _body,
    'options': [
      for (var i = 1; i <= 12; i++) {'number': i, 'label': 'Option $i', 'description': 'What option $i does'},
    ],
    'selected': 1,
  },
);

late DhKeyPair _key;

void main() {
  setUpAll(() async => _key = await DhKeyPair.generate());
  for (final d in _devices) {
    testWidgets('long menu title+body+many options keep cancel and first option on screen @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_menu()]);
      final bottom = d.size.height - d.inset;
      final out = <String>[];
      for (final label in ['Option 1', '취소 (Esc)']) {
        final f = find.text(label);
        expect(f, findsOneWidget, reason: label);
        final r = tester.getRect(f);
        final hit = f.hitTestable().evaluate().isNotEmpty;
        // ignore: avoid_print
        print('[${d.name}] "$label" top=${r.top.toStringAsFixed(0)} bottom=${r.bottom.toStringAsFixed(0)} hit=$hit');
        if (r.bottom > bottom || r.top < 0 || !hit) out.add('$label (bottom=${r.bottom.toStringAsFixed(0)}, hit=$hit)');
      }
      final card = tester.getRect(find.byType(PermissionCard));
      // ignore: avoid_print
      print('[${d.name}] card height=${card.height.toStringAsFixed(0)} errors=${run.errors}');
      expect(run.errors, isEmpty);
      expect(out, isEmpty, reason: 'controls pushed off screen at ${d.name} (visible to $bottom)');
    });
  }
}

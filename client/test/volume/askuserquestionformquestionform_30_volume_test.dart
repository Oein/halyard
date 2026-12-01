// AskUserQuestion at its maximum (4 questions x 4 options, long text): the
// form must lay out without overflow and keep 답하기 / 건너뛰기 on screen and
// tappable, also while the phone keyboard is open.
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
  const _Device(this.name, this.size, {this.inset = 0, this.phone = true});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
}

const _devices = [
  _Device('390x844', Size(390, 844)),
  _Device('390x844+kb336', Size(390, 844), inset: 336),
  _Device('820x1180 tablet', Size(820, 1180)),
  _Device('1280x800 desktop', Size(1280, 800), phone: false),
  _Device('1000x640 desktop', Size(1000, 640), phone: false),
];

PermissionRequest _question() => PermissionRequest(
  sessionId: 's',
  requestId: 'q1',
  kind: 'question',
  toolName: 'AskUserQuestion',
  input: {
    'questions': [
      for (var q = 0; q < 4; q++)
        {
          'question': 'Question $q: ${'which of these approaches should we take for the database migration? ' * 3}',
          'header': 'Header $q',
          'multiSelect': q.isOdd,
          'options': [
            for (var o = 0; o < 4; o++)
              {'label': 'Option $o ${'a fairly long label ' * 2}', 'description': 'Desc $o ' * 20},
          ],
        },
    ],
  },
);

void Function(FlutterErrorDetails)? _old;

Future<List<String>> _pump(WidgetTester tester, _Device d, PermissionRequest req) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 20);
    tester.view.viewPadding = const FakeViewPadding(top: 20);
  }
  addTearDown(tester.view.reset);
  final errors = <String>[];
  _old = FlutterError.onError;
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
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  ctl.addPending(req);
  await tester.pump();
  await tester.pump();
  return errors;
}

/// Each control must be built, inside the visible area (above the keyboard)
/// and hit-testable as the card first appears.
List<String> _offscreen(WidgetTester tester, _Device d, List<String> controls) {
  final visible = d.size.height - d.inset;
  final bad = <String>[];
  for (final c in controls) {
    final f = find.text(c);
    if (f.evaluate().isEmpty) {
      bad.add('"$c" not built');
      continue;
    }
    final r = tester.getRect(f.first);
    final hit = f.first.hitTestable().evaluate().isNotEmpty;
    if (r.top < 0 || r.bottom > visible || !hit) {
      bad.add('"$c" at ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)} hit=$hit (visible 0..$visible)');
    }
  }
  return bad;
}

void main() {
  for (final d in _devices) {
    testWidgets('AskUserQuestion 4x4 long text: no overflow, 답하기 / 건너뛰기 on screen @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, _question());
      final bad = _offscreen(tester, d, ['답하기', '건너뛰기']);
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} bad=$bad');
      expect(errors, isEmpty, reason: 'layout errors');
      expect(bad, isEmpty, reason: 'action buttons out of view @ ${d.name}');
    });
  }

  testWidgets('AskUserQuestion 4x4: typing an answer with the phone keyboard open does not overflow', (tester) async {
    const d = _Device('390x844', Size(390, 844));
    final errors = await _pump(tester, d, _question());
    await tester.showKeyboard(find.widgetWithText(TextField, '직접 답하기').first);
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pump();
    await tester.pump();
    final field = tester.getRect(find.widgetWithText(TextField, '직접 답하기').first);
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _old;
    // ignore: avoid_print
    print('[kb typing] errors=${errors.toSet()} field=$field');
    expect(errors, isEmpty, reason: 'layout errors with keyboard open');
    expect(field.bottom, lessThanOrEqualTo(844 - 336), reason: 'focused answer field under the keyboard');
  });
}

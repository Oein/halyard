// The inspector's ports section with many ports: Claude shared a handful
// (share_port) and the user opened more over the app's life (the opened
// list is per server connection, so it collects ports from every session
// and is only trimmed from the ports screen). Every other inspector list
// is clamped (ClampedColumn); the ports should be too, so the changed
// files and the session section stay in view, and a row's full label
// should be reachable from its tooltip.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/inspector.dart';
import 'package:remote_cl/ui/theme.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : {};
}

const _label = 'Storybook for the design system components preview';

Map<String, dynamic> _info({int shared = 0}) => {
  'id': 's',
  'state': 'working',
  'cwd': '/srv/app',
  'ports': [
    for (var i = 0; i < shared; i++) {'port': 3000 + i, 'label': '$_label $i', 'path': '/'},
  ],
};

Future<_FnConn> _setup(WidgetTester tester, Size size, {int shared = 6, int opened = 12}) async {
  await tester.binding.setSurfaceSize(size);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _FnConn(key);
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson(_info(shared: shared)));
  for (var i = 0; i < opened; i++) {
    conn.ports.markOpened(8000 + i);
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 280,
            height: size.height,
            child: Inspector(ctl: ctl),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return conn;
}

Future<void> _teardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 2));
  await tester.binding.setSurfaceSize(null);
}

int _portRows() => find.textContaining('Claude가 공유').evaluate().length + find.text('직접 연 포트').evaluate().length;

void main() {
  for (final (name, size) in [('small desktop', Size(1000, 640)), ('desktop', Size(1280, 800))]) {
    testWidgets('18 ports on $name: the list is clamped like the other sections', (tester) async {
      await _setup(tester, size);
      expect(find.text('포트 · 18'), findsOneWidget);
      final rows = _portRows();
      // ignore: avoid_print
      print('$name: $rows port rows built');
      expect(rows, lessThanOrEqualTo(4), reason: 'ports are not clamped: all $rows rows are laid out');
      expect(find.textContaining('개 더 보기'), findsWidgets);
      await _teardown(tester);
    });

    testWidgets('18 ports on $name: the changed files header stays in view', (tester) async {
      await _setup(tester, size);
      final files = find.textContaining('바뀐 파일');
      expect(files, findsOneWidget);
      final top = tester.getTopLeft(files).dy;
      // ignore: avoid_print
      print('$name: 바뀐 파일 header at y=$top over a ${size.height} px view');
      expect(top, lessThan(size.height), reason: 'the ports push 바뀐 파일 below the fold');
      await _teardown(tester);
    });
  }

  testWidgets('a shared port row shows its full label in its tooltip', (tester) async {
    await _setup(tester, const Size(1000, 640), shared: 1, opened: 0);
    final messages = tester.widgetList<Tooltip>(find.byType(Tooltip)).map((t) => t.message ?? '').toList();
    expect(
      messages.any((m) => m.contains('$_label 0')),
      isTrue,
      reason: 'the label is ellipsized in a 280 px column and no tooltip carries it: $messages',
    );
    await _teardown(tester);
  });
}

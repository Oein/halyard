// The inspector's plan (TodoWrite) under volume: many long todo items must
// not push the sections below it (바뀐 파일, 세션, 터미널 열기) thousands of
// pixels down. Every other inspector list is folded and clamped; the plan
// should be too.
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

String _text(int i, int chars) {
  final base = 'Step $i: refactor the module and update every caller so the new API is used consistently, ';
  return (base * (chars ~/ base.length + 1)).substring(0, chars);
}

List<TimelineEvent> _events(int todos, int chars) => [
  TimelineEvent(
    seq: 1,
    kind: EventKind.toolUse,
    toolName: 'TodoWrite',
    toolUseId: 'todo',
    input: {
      'todos': [
        for (var i = 0; i < todos; i++)
          {
            'content': _text(i, chars),
            'activeForm': _text(i, chars),
            'status': i < todos - 3
                ? 'completed'
                : i == todos - 3
                ? 'in_progress'
                : 'pending',
          },
      ],
    },
  ),
];

Map<String, dynamic> _info() => {'id': 's', 'state': 'working', 'cwd': '/srv/app', 'model': 'claude-opus'};

void main() {
  for (final (name, size, width, todos, chars) in [
    ('phone sheet, 120x500', const Size(390, 844), 390.0, 120, 500),
    ('tablet, 120x500', const Size(820, 1180), 320.0, 120, 500),
    ('desktop, 120x500', const Size(1280, 800), 320.0, 120, 500),
    ('small desktop, 120x500', const Size(1000, 640), 280.0, 120, 500),
    // A more ordinary long plan: 25 items of 200 chars.
    ('desktop, 25x200', const Size(1280, 800), 320.0, 25, 200),
    ('phone sheet, 25x200', const Size(390, 844), 390.0, 25, 200),
  ]) {
    testWidgets('plan with many long todos on $name keeps the sections below it near', (tester) async {
      await tester.binding.setSurfaceSize(size);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      final ctl = conn.controller('s');
      ctl.updateInfo(SessionInfo.fromJson(_info()));
      ctl.addEvents(_events(todos, chars));
      final height = size.height * (name.startsWith('phone') ? 0.7 : 1);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                height: height,
                child: Inspector(ctl: ctl, onTerminal: () {}),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      // ignore: avoid_print
      print('$name: scroll extent ${pos.maxScrollExtent.round()} px over a ${pos.viewportDimension.round()} px view');

      // Scroll to the end (the list builds lazily, so its extent grows as
      // it is measured), then back up to the '바뀐 파일' header and see how
      // far down the list it sits.
      for (var last = -1.0; last != pos.maxScrollExtent;) {
        last = pos.maxScrollExtent;
        pos.jumpTo(last);
        await tester.pump();
      }
      expect(find.text('터미널 열기'), findsOneWidget);
      final files = find.textContaining('바뀐 파일');
      await tester.scrollUntilVisible(files, -200, scrollable: find.byType(Scrollable).first);
      final view = tester.getTopLeft(find.byType(Scrollable).first).dy;
      final filesOffset = tester.getTopLeft(files).dy - view + pos.pixels;
      // ignore: avoid_print
      print('$name: extent ${pos.maxScrollExtent.round()} px; 바뀐 파일 header at ${filesOffset.round()} px into the list');

      // The plan is one section among several: the sections below it start
      // within about one and a half views of the top, as with a clamped list.
      expect(
        filesOffset,
        lessThanOrEqualTo(pos.viewportDimension * 1.5),
        reason: 'the plan alone pushes 바뀐 파일 ${filesOffset.round()} px down',
      );
      expect(pos.maxScrollExtent, lessThanOrEqualTo(pos.viewportDimension * 2));

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      await tester.binding.setSurfaceSize(null);
    });
  }
}

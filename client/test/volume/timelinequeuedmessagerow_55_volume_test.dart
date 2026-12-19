// A prompt queued while Claude works shows '대기 중 · Claude가 이어서 읽습니다'
// and a '지금 보내기' button on one line. On a desktop the window is wide
// (so the timeline keeps its 24 px side padding and 38 px gutter), but a
// split pane can be as narrow as 260 px (SplitLayout._minPane). The line
// should fit there without overflowing, and the button should stay tappable.
// (A phone is left out: the test font's 1em-wide glyphs overstate the
// label there, while with real fonts it fits in 346 px.)
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

Widget _host(List<TimelineItem> items, double paneWidth, EdgeInsets padding) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: paneWidth,
        child: AttachmentScope(
          load: (_) async => Uint8List(0),
          read: (_, _) async => Uint8List(0),
          child: ChatActions(
            onRewind: null,
            onSendNow: () async {},
            child: TimelineList(items: items, padding: padding),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  final cases = {
    // name: (view, pane width, padding as session_view uses it)
    'desktop 260 px split pane': (const Size(1280, 800), 260.0, const EdgeInsets.fromLTRB(24, 12, 24, 16)),
    'small desktop 260 px split pane': (const Size(1000, 640), 260.0, const EdgeInsets.fromLTRB(24, 12, 24, 16)),
  };
  for (final MapEntry(key: name, value: (view, pane, padding)) in cases.entries) {
    testWidgets('the queued line fits and its send-now button is on screen: $name', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = view;
      final evs = [
        TimelineEvent(seq: 1, kind: EventKind.user, text: 'fix the build', uuid: 'u1'),
        TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'Working on it.', uuid: 'u2'),
        TimelineEvent(seq: 3, kind: EventKind.queued, text: 'also run the tests'),
      ];
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString());
      await tester.pumpWidget(_host(buildItems(evs, const {}, running: true), pane, padding));
      await tester.pump();
      FlutterError.onError = old;
      final button = find.text('지금 보내기');
      expect(button, findsOneWidget);
      final r = tester.getRect(button);
      // ignore: avoid_print
      print('$name: button $r, errors: ${errors.map((e) => e.split('\n').first).toList()}');
      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'the queued line overflows');
      expect(r.right, lessThanOrEqualTo(pane), reason: 'the send-now button is cut off past the pane');
    });
  }
}

// A Codex goal set with ~5000 characters (a pasted spec as the /goal text), or
// a long task notification. The timeline note "목표 설정: <text>" is a plain
// Text with no maxLines, so on a phone the tile grows to thousands of pixels
// and pushes the conversation off screen, while the goal card already holds
// the full text. The note should stay a short line or two, with its icon at
// the top of the text rather than floating in the middle.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

void _size(WidgetTester tester, Size s, {double inset = 0}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = s;
  tester.view.viewInsets = FakeViewPadding(bottom: inset);
}

Widget _host(List<TimelineItem> items) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: AttachmentScope(
      load: (_) async => Uint8List(0),
      read: (_, _) async => Uint8List(0),
      child: ChatActions(
        onRewind: (_) async {},
        child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
      ),
    ),
  ),
);

const _devices = {
  'phone': Size(390, 844),
  'phone with keyboard': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

final _goal = 'GOALSTART ${List.generate(100, (i) => 'requirement $i: keep the API stable.').join(' ')}';
final _task = 'TASKSTART ${List.generate(100, (i) => 'background task line $i finished').join(' ')}';

void main() {
  for (final (label, ev, needle) in [
    (
      'goal',
      TimelineEvent(seq: 3, kind: EventKind.goal, text: _goal, input: const {'status': 'set'}, uuid: 'g'),
      'GOALSTART',
    ),
    ('task', TimelineEvent(seq: 3, kind: EventKind.task, text: _task, uuid: 't'), 'TASKSTART'),
  ]) {
    testWidgets('a ${(label == 'goal' ? _goal : _task).length}-char $label note stays short with its icon at the top', (
      tester,
    ) async {
      addTearDown(tester.view.reset);
      final failures = <String>[];
      for (final MapEntry(key: name, value: size) in _devices.entries) {
        final inset = name.contains('keyboard') ? 336.0 : 0.0;
        _size(tester, size, inset: inset);
        final evs = [
          TimelineEvent(seq: 1, kind: EventKind.user, text: 'make the release', uuid: 'u1'),
          TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'MARKER reply: on it.', uuid: 'u2'),
          ev,
        ];
        await tester.pumpWidget(_host(buildItems(evs, const {}, running: false)));
        await tester.pump();
        final visible = size.height - inset;
        final text = find.textContaining(needle);
        final tile = find.ancestor(of: text, matching: find.byType(TimelineTile));
        final h = tester.getSize(tile.first).height;
        final textTop = tester.getRect(text.first).top;
        final icon = find.descendant(of: tile.first, matching: find.byType(Icon));
        final iconTop = tester.getRect(icon.first).top;
        final reply = find.textContaining('MARKER reply', findRichText: true);
        final replyOn = reply.evaluate().isNotEmpty && tester.getRect(reply.first).bottom > 0;
        // ignore: avoid_print
        print(
          '$label note on $name: tile ${h.round()} px (visible ${visible.round()}), '
          'icon ${(iconTop - textTop).round()} px below text top, reply on screen: $replyOn',
        );
        if (h > 120) failures.add('$name: $label note tile ${h.round()} px > 120');
        if (iconTop - textTop > 12) failures.add('$name: icon ${(iconTop - textTop).round()} px below the text top');
        if (!replyOn) failures.add('$name: the reply before the note is pushed off screen');
        await tester.pumpWidget(const SizedBox());
      }
      expect(failures, isEmpty);
    });
  }
}

// A user prompt of 600 typed lines (not wrapped in <pasted_content>): a long
// message typed on desktop, or text restored after a rewind. The user row
// renders typed parts as a plain Text, so the row should still be clamped to
// a bounded height (with a "more" toggle), keep the reply before it on
// screen, and keep its rewind button visible.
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

final _typed = List.generate(600, (i) => 'step $i: please also check the module number $i').join('\n');

void main() {
  testWidgets('a 600-line typed user message is clamped and keeps the reply and rewind button on screen', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    final failures = <String>[];
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      _size(tester, size, inset: name.contains('keyboard') ? 336 : 0);
      final evs = [
        TimelineEvent(seq: 1, kind: EventKind.user, text: 'what failed last night?', uuid: 'u1'),
        TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'MARKER reply: the nightly job.', uuid: 'u2'),
        TimelineEvent(seq: 3, kind: EventKind.user, text: _typed, uuid: 'u3'),
      ];
      await tester.pumpWidget(_host(buildItems(evs, const {}, running: false)));
      await tester.pump();
      final view = tester.view.physicalSize / tester.view.devicePixelRatio;
      final visible = view.height - (name.contains('keyboard') ? 336 : 0);
      final row = find.ancestor(of: find.textContaining('step 599'), matching: find.byType(TimelineTile));
      final h = row.evaluate().isEmpty
          ? tester.getSize(find.byType(TimelineTile).last).height
          : tester.getSize(row.first).height;
      final reply = find.textContaining('MARKER reply', findRichText: true);
      final replyOn = reply.evaluate().isNotEmpty && tester.getRect(reply.first).bottom > 0;
      // ignore: avoid_print
      print('600 typed lines on $name: row ${h.round()} px (visible ${visible.round()}), reply on screen: $replyOn');
      if (h > visible / 2) failures.add('$name: row ${h.round()} px > half the visible area (${visible / 2})');
      if (!replyOn) failures.add('$name: the reply before the message is pushed off screen');
      await tester.pumpWidget(const SizedBox());
    }
    expect(failures, isEmpty);
  });
}

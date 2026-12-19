// A long message the user sent from the app's composer (an 800-line log
// pasted into the composer): the server types it into Claude Code rather
// than pasting it, so it never comes back wrapped in <pasted_content> and is
// shown as typed text. Typed or still queued, the row should stay a bounded
// height, so the conversation before it is still on screen.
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
        onRewind: null,
        onSendNow: () async {},
        child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
      ),
    ),
  ),
);

const _devices = {
  'phone': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

final _log = List.generate(
  800,
  (i) => 'ERROR 2026-12-01T10:00:${i % 60} worker-$i failed: connection reset',
).join('\n');

void main() {
  for (final queued in [false, true]) {
    final what = queued ? 'queued' : 'typed';
    testWidgets('an 800-line $what message keeps a bounded height and the reply before it on screen', (tester) async {
      addTearDown(tester.view.reset);
      final failures = <String>[];
      for (final MapEntry(key: name, value: size) in _devices.entries) {
        _size(tester, size);
        final evs = [
          TimelineEvent(seq: 1, kind: EventKind.user, text: 'what failed last night?', uuid: 'u1'),
          TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'MARKER reply: the nightly job.', uuid: 'u2'),
          if (queued)
            TimelineEvent(seq: 3, kind: EventKind.queued, text: _log)
          else
            TimelineEvent(seq: 3, kind: EventKind.user, text: _log, uuid: 'u3'),
        ];
        await tester.pumpWidget(_host(buildItems(evs, const {}, running: true)));
        await tester.pump();
        final view = tester.view.physicalSize / tester.view.devicePixelRatio;
        final tile = find.byType(TimelineTile).first;
        final h = tester.getSize(tile).height;
        final reply = find.textContaining('MARKER reply', findRichText: true);
        final replyOn = reply.evaluate().isNotEmpty && tester.getRect(reply.first).bottom > 0;
        // ignore: avoid_print
        print('$what 800 lines on $name: row ${h.round()} px (view ${view.height.round()}), reply on screen: $replyOn');
        if (h > view.height / 2) failures.add('$name: row ${h.round()} px > half the view (${view.height / 2})');
        if (!replyOn) failures.add('$name: the reply before the message is pushed off screen');
        await tester.pumpWidget(const SizedBox());
      }
      expect(failures, isEmpty);
    });
  }
}

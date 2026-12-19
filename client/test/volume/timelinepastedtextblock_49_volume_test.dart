// A prompt carrying 5000 pasted lines (Claude Code wraps them in
// <pasted_content>). Folded, the pill is one line. Opened, the block should
// still be bounded (show a slice and a "show all" toggle, or scroll inside a
// capped box) rather than lay out every line as one Text, a tile tens of
// thousands of pixels tall that stays alive while scrolled away.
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

final _paste = List.generate(5000, (i) => 'log line $i: request handled in ${i % 97} ms').join('\n');

void main() {
  testWidgets('an opened 5000-line pasted block stays bounded', (tester) async {
    addTearDown(tester.view.reset);
    final failures = <String>[];
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      final inset = name.contains('keyboard') ? 336.0 : 0.0;
      _size(tester, size, inset: inset);
      final evs = [
        TimelineEvent(
          seq: 1,
          kind: EventKind.user,
          text: 'why is this slow?\n<pasted_content>\n$_paste\n</pasted_content>',
          uuid: 'u1',
        ),
        TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'MARKER reply: the cache misses.', uuid: 'u2'),
      ];
      await tester.pumpWidget(_host(buildItems(evs, const {}, running: false)));
      await tester.pump();
      final pill = find.textContaining('붙여넣은 텍스트');
      expect(pill, findsOneWidget, reason: name);
      final folded = tester.getSize(find.ancestor(of: pill, matching: find.byType(TimelineTile)).first).height;
      await tester.tap(pill);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final tile = find.ancestor(of: pill, matching: find.byType(TimelineTile));
      final h = tile.evaluate().isEmpty ? double.infinity : tester.getSize(tile.first).height;
      final visible = size.height - inset;
      // ignore: avoid_print
      print(
        '5000 pasted lines on $name: folded ${folded.round()} px, opened ${h.round()} px (visible ${visible.round()})',
      );
      if (h > visible * 1.5)
        failures.add('$name: opened paste tile ${h.round()} px > 1.5x visible (${visible.round()})');
      await tester.pumpWidget(const SizedBox());
    }
    expect(failures, isEmpty);
  });
}

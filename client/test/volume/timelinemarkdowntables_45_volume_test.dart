// A wide markdown table in Claude's reply (14 columns) must stay readable at
// phone, tablet and desktop sizes: columns keep a readable width and the
// table scrolls sideways instead of squeezing every column to fit.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

const _devices = {
  'phone': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

void main() {
  setUpAll(() async {
    final loader = FontLoader('Inter');
    for (final f in ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']) {
      loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
    }
    await loader.load();
  });

  testWidgets('a 14-column markdown table keeps readable columns and scrolls sideways', (tester) async {
    addTearDown(tester.view.reset);
    final header = '| ${List.generate(14, (i) => 'Column header $i').join(' | ')} |';
    final rule = '|${List.filled(14, '---').join('|')}|';
    final row = '| ${List.generate(14, (i) => 'value-$i-somewhat-long').join(' | ')} |';
    final table = [header, rule, row, row, row].join('\n');
    final failures = <String>[];
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: MarkdownText(table)),
          ),
        ),
      );
      await tester.pump();
      final cell = tester.getSize(find.textContaining('Column header 0', findRichText: true).first);
      final md = tester.getSize(find.byType(MarkdownText));
      final sideways = find.descendant(
        of: find.byType(MarkdownText),
        matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.right),
      );
      // ignore: avoid_print
      print(
        '$name: header cell ${cell.width.round()}x${cell.height.round()}, '
        'markdown ${md.height.round()} px tall, horizontal scroll: ${sideways.evaluate().isNotEmpty}',
      );
      // "Column header 0" is about 100 px wide at 14 px; a cell narrower than
      // a single word wraps a few letters per line.
      if (cell.width < 60) failures.add('$name: header cell text only ${cell.width.round()} px wide');
      if (sideways.evaluate().isEmpty) failures.add('$name: table does not scroll sideways');
      if (md.height > size.height) failures.add('$name: a 4-row table is ${md.height.round()} px tall');
    }
    await tester.pumpWidget(const SizedBox());
    expect(failures, isEmpty);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

void main() {
  for (final offset in [110.0, 900.0]) {
    testWidgets('keeps history in place at scroll offset $offset', (
      tester,
    ) async {
      final controller = ScrollController();
      final history = [
        for (var i = 1; i <= 60; i++)
          TextItem(
            TimelineEvent(
              seq: i,
              kind: EventKind.assistantText,
              text: 'Reply $i',
            ),
          ),
      ];
      final rows = ValueNotifier<List<TimelineItem>>(history);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: rows,
              builder: (context, items, _) =>
                  TimelineList(items: items, controller: controller),
            ),
          ),
        ),
      );
      controller.jumpTo(offset);
      await tester.pump();

      final visible = find.byType(TimelineTile).evaluate().where((element) {
        final row = find.byWidget(element.widget);
        final y = tester.getTopLeft(row).dy;
        return y > 0 && y < 540;
      }).toList();
      expect(visible, isNotEmpty);
      final marker = find.byWidget(visible.last.widget);
      final before = tester.getTopLeft(marker);

      rows.value = [...history, StreamItem('New reply', 61)];
      await tester.pump();
      expect(tester.getTopLeft(marker).dy, closeTo(before.dy, 0.01));

      rows.value = [
        ...history,
        StreamItem(List.filled(45, 'More text').join('\n\n'), 61),
      ];
      await tester.pump();
      expect(tester.getTopLeft(marker).dy, closeTo(before.dy, 0.01));

      controller.jumpTo(0);
      await tester.pump();
      rows.value = [...history, StreamItem('Newest reply', 61)];
      await tester.pump();
      expect(controller.offset, 0);
      expect(find.text('Newest reply'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      rows.dispose();
      controller.dispose();
    });
  }
}

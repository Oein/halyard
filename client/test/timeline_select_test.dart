import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

void main() {
  final history = [
    for (var i = 1; i <= 30; i++)
      TextItem(TimelineEvent(seq: i, kind: EventKind.assistantText, text: 'Reply number $i here')),
  ];
  List<TimelineItem> streaming(int lines) =>
      withStreaming(history, 30, List.generate(lines, (i) => 'stream line $i').join('\n'));
  Finder text(String s) => find.textContaining(s, findRichText: true);

  String? copied;
  Future<ValueNotifier<List<TimelineItem>>> show(WidgetTester tester, ScrollController controller) async {
    copied = null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final rows = ValueNotifier(streaming(1));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark).copyWith(platform: TargetPlatform.macOS),
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: rows,
            builder: (context, items, _) => TimelineList(items: items, controller: controller),
          ),
        ),
      ),
    );
    return rows;
  }

  Future<void> copy(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  }

  // At the latest (0) the reply pushes history up; scrolled up, the offset
  // is corrected to keep it in place.
  for (final (offset, row) in [(0.0, 27), (300.0, 18)]) {
    testWidgets('a drag keeps its selection while a reply streams in, at offset $offset', (tester) async {
      final controller = ScrollController();
      final rows = await show(tester, controller);
      controller.jumpTo(offset);
      await tester.pump();

      final target = text('Reply number $row here');
      final before = tester.getRect(target);
      final drag = await tester.startGesture(before.centerLeft + const Offset(0.5, 0), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await drag.moveTo(before.center);
      await tester.pump();
      for (var lines = 2; lines < 6; lines++) {
        rows.value = streaming(lines);
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(tester.getRect(target), before);
      await drag.moveTo(before.centerRight - const Offset(0.5, 0));
      await tester.pump();
      await drag.up();
      await tester.pump();

      await copy(tester);
      expect(copied, 'Reply number $row here');
      // Released, the list catches up.
      controller.jumpTo(0);
      await tester.pump();
      expect(text('stream line 4'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('a selected part of the streaming reply holds still until unselected', (tester) async {
    final rows = await show(tester, ScrollController());
    final r = tester.getRect(text('stream line 0'));
    final drag = await tester.startGesture(r.topLeft + const Offset(1, 5), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await drag.moveTo(r.topLeft + const Offset(300, 5));
    await tester.pump();
    await drag.up();
    await tester.pump();

    rows.value = streaming(3);
    await tester.pump();
    expect(text('stream line 2'), findsNothing);
    await copy(tester);
    expect(copied, 'stream line 0');

    await tester.pump(const Duration(seconds: 1));
    await tester.tapAt(const Offset(700, 20), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump();
    expect(text('stream line 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}

// An opened Agent/Task call with a very long prompt (1500 lines) on a phone:
// the prompt must be clamped like the other long tool inputs (Write keeps 30
// lines), so the row stays a bounded height and the "진행 상황 보기" button
// under it is reachable without scrolling past tens of thousands of pixels.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/sticky_fold.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';

int _seq = 1;
TimelineEvent _ev(String kind, {String text = '', String? name, Map<String, dynamic>? input, String? id}) =>
    TimelineEvent(seq: _seq++, kind: kind, text: text, toolName: name, input: input, toolUseId: id, uuid: 'u$_seq');

Widget _host(List<TimelineItem> items, {List<AgentInfo> agents = const []}) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: AttachmentScope(
      load: (_) async => Uint8List(0),
      read: (_, _) async => Uint8List(0),
      child: ChatActions(
        onRewind: null,
        agents: agents,
        onOpenAgent: (_) {},
        child: StickyFold(
          child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
        ),
      ),
    ),
  ),
);

List<TimelineItem> _items(List<TimelineEvent> evs) => buildItems(evs, {
  for (final e in evs)
    if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
});

void main() {
  setUpAll(() async {
    for (final (family, files) in [
      ('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']),
      ('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']),
    ]) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
      }
      await loader.load();
    }
  });

  for (final tool in ['Agent', 'Task']) {
    testWidgets('opened $tool row with a 1500-line prompt stays bounded on a phone', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      const size = Size(390, 844);
      tester.view.physicalSize = size;
      final prompt = [for (var i = 0; i < 1500; i++) 'Step $i: check the module and report what you find.'].join('\n');
      final use = _ev(
        EventKind.toolUse,
        name: tool,
        id: 't1',
        input: {'description': 'Review the auth flow', 'prompt': prompt},
      );
      final agent = AgentInfo(id: 'a1', toolUseId: 't1', type: 'general-purpose', running: true, activity: 'Read');
      await tester.pumpWidget(_host(_items([use]), agents: [agent]));
      await tester.pump();

      // Open the row.
      await tester.tap(find.byType(FoldChevron));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final row = find.byType(ToolRow);
      expect(row, findsOneWidget);
      final height = tester.getSize(row).height;
      expect(height, lessThanOrEqualTo(size.height), reason: 'opened $tool row is ${height.round()}px tall');

      // The button to open the subagent sits right under the prompt, on screen.
      final button = find.text('진행 상황 보기');
      expect(button, findsOneWidget);
      expect(tester.getRect(button).bottom, lessThanOrEqualTo(size.height));
      await tester.pumpWidget(const SizedBox());
    });
  }
}

// A running Agent call's header row (agent type pill, activity status,
// chevron) must fit on a phone and in a narrow desktop pane without a
// RenderFlex overflow clipping the chevron and status off the right edge.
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

  const sizes = {'phone': Size(390, 844), 'narrow pane': Size(320, 700)};
  for (final type in ['general-purpose', 'feature-dev:code-reviewer']) {
    for (final MapEntry(key: name, value: size) in sizes.entries) {
      testWidgets('running "$type" Agent header fits: $name', (tester) async {
        addTearDown(tester.view.reset);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        final use = _ev(EventKind.toolUse, name: 'Agent', id: 't1', input: {'description': 'Review the auth flow'});
        final agent = AgentInfo(
          id: 'a1',
          toolUseId: 't1',
          type: type,
          running: true,
          activity: 'Read lib/ui/session_view.dart',
        );
        final errors = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
        try {
          await tester.pumpWidget(_host(_items([use]), agents: [agent]));
          await tester.pump();
        } finally {
          FlutterError.onError = old;
        }
        expect(errors, isEmpty, reason: 'header row overflowed at $name');
        // The chevron stays inside the screen.
        final chevron = find.byType(FoldChevron);
        expect(chevron, findsOneWidget);
        expect(tester.getRect(chevron).right, lessThanOrEqualTo(size.width));
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}

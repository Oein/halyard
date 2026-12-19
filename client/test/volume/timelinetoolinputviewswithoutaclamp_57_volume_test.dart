// Tool input views that grow without a clamp, on a phone (390x844):
// - TodoWrite opens by default; with 120 todos the row runs to thousands of px.
// - MultiEdit with 50 edits draws 50 DiffViews (each capped, but unlimited in count).
// - An MCP tool's one-line prose field (plain Text, not _Code) of several thousand chars.
// - A Workflow script's meta description of several thousand chars.
// Each opened row should stay within about a screen, the way Write (30 lines) and
// the code fields (12 lines) already do.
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

Widget _host(List<TimelineItem> items) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: AttachmentScope(
      load: (_) async => Uint8List(0),
      read: (_, _) async => Uint8List(0),
      child: ChatActions(
        onRewind: null,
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

const _sentence = 'The quick brown fox jumps over the lazy dog while the team reviews the release notes. ';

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

  final cases = <(String, String, Map<String, dynamic>, bool)>[
    (
      'TodoWrite with 120 todos (open by default)',
      'TodoWrite',
      {
        'todos': [
          for (var i = 0; i < 120; i++)
            {'content': 'Fix lint warning $i in module', 'status': i < 30 ? 'completed' : 'pending'},
        ],
      },
      false,
    ),
    (
      'MultiEdit with 50 edits',
      'MultiEdit',
      {
        'file_path': '/src/app.dart',
        'edits': [
          for (var i = 0; i < 50; i++) {'old_string': 'final a$i = 1;\nfinal b$i = 2;', 'new_string': 'final a$i = 3;'},
        ],
      },
      true,
    ),
    (
      'MCP tool with a 6000-char one-line prose field',
      'mcp__docs__create',
      {'title': 'Notes', 'body': _sentence * 70},
      true,
    ),
    ('WebFetch with a 6000-char prompt', 'WebFetch', {'url': 'https://example.com', 'prompt': _sentence * 70}, true),
    (
      'Workflow with a 6000-char description',
      'Workflow',
      {
        'script':
            "export const meta = { name: 'big', description: '${_sentence * 70}', phases: [{ title: 'One' }] };\nexport default async () => {};",
      },
      true,
    ),
  ];

  for (final (label, tool, input, tap) in cases) {
    testWidgets('$label stays within a phone screen', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      const size = Size(390, 844);
      tester.view.physicalSize = size;
      final use = _ev(EventKind.toolUse, name: tool, id: 't1', input: input);
      await tester.pumpWidget(_host(_items([use])));
      await tester.pump();
      if (tap) {
        await tester.tap(find.byType(FoldChevron).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(find.byType(ToolInputView), findsOneWidget, reason: 'row should be open');
      final height = tester.getSize(find.byType(ToolRow)).height;
      expect(height, lessThanOrEqualTo(size.height), reason: '$label: opened row is ${height.round()}px tall');
      await tester.pumpWidget(const SizedBox());
    });
  }
}

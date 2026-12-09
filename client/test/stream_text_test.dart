import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/stream_text.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

// A reply as Claude Code 2.1.332 draws it, read off the screen.
const _screen = '''Plan

This plan uses bold emphasis for key ideas and inline code for identifiers like main_go.

- Define the scope and the expected outputs
- Build a minimal working prototype

1. Write the core function and its tests.
2. Run the tests and fix any failures.

package main
func main() {
        fmt.Println("Hello, *plan*!")
}

┌────────┬───────┐
│  Step  │ Owner │
├────────┼───────┤
│ Draft  │ Alice │
├────────┼───────┤
│ Review │ Bob   │
└────────┴───────┘

The first phase is about clarity.''';

void main() {
  test('a reply off the screen keeps its lines, lists and table', () {
    final md = screenToMarkdown(_screen);
    expect(md, contains('- Define the scope'));
    expect(md, contains('1. Write the core'));
    expect(md, contains('| Step | Owner |\n| --- | --- |\n| Draft | Alice |\n| Review | Bob |'));
    expect(md, contains('func main() {  \n        fmt.Println'));
    expect(md, contains(r'main\_go'), reason: 'taken literally');
    expect(md, contains(r'\*plan\*'));
  });

  testWidgets('and shows them so', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: SingleChildScrollView(child: MarkdownText(screenToMarkdown(_screen)))),
      ),
    );
    expect(find.byType(Table), findsOneWidget);
    expect(find.textContaining('"Hello, *plan*!"', findRichText: true), findsOneWidget);
    // The code's lines did not run together.
    expect(find.textContaining('package main func', findRichText: true), findsNothing);
    expect(find.textContaining('main_go', findRichText: true), findsOneWidget);
  });

  testWidgets(
    'a streamed pipe table stays a table as the divider and rows arrive',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const header = '| 항목 | 설명 | 상태 |';
      const divider = '| :--- | --- | ---: |';
      const updates = [
        '$header\n| :-',
        '$header\n$divider\n| Go',
        '$header\n$divider\n| Go | 빠름 | 완료 |\n| Rust | 스트리밍 중',
        '$header\n$divider\n| Go | 빠름 | 완료 |\n| Rust | 스트리밍 중 | 확인 |\n다음 문단',
      ];
      for (final screen in updates) {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(body: MarkdownText(screenToMarkdown(screen))),
          ),
        );
        final table = find.byType(Table);
        expect(table, findsOneWidget);
        expect(
          tester
              .widget<Table>(table)
              .children
              .every((row) => row.children.length == 3),
          isTrue,
        );
      }
      expect(find.text('다음 문단', findRichText: true), findsOneWidget);
      expect(find.text('스트리밍 중', findRichText: true), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('escaped pipes stay in their cells and plain pipes stay in prose', () {
    const screen = '| 표현식 | 결과 |\n| --- | ---: |\n| `a\\|b` | true';
    expect(screenToMarkdown(screen), '$screen |');
    expect(screenToMarkdown('a | b\n---'), isNot(contains('| --- | --- |')));
    expect(screenToMarkdown(screen, repairTables: false), startsWith(r'\|'));
  });

  test(
    'a partial drawn header keeps the columns signaled by the top border',
    () {
      expect(
        screenToMarkdown('┌──────┬──────┬──────┐\n│ 이름 │ 설명'),
        '| 이름 | 설명 |  |\n| --- | --- | --- |',
      );
    },
  );

  testWidgets('tools show their input as fields, not JSON', (tester) async {
    TimelineEvent use(String name, Map<String, dynamic> input) =>
        TimelineEvent(seq: 1, kind: EventKind.toolUse, toolName: name, toolUseId: name, input: input);
    final done = TimelineEvent(
      seq: 2,
      kind: EventKind.toolResult,
      toolUseId: 'Edit',
      text: 'The file has been updated successfully.',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                ToolInputView(name: 'Grep', input: const {'pattern': 'func main', 'path': 'server', '-i': true}),
                ToolInputView(name: 'mcp__docs__search', input: const {'query': 'rate limits', 'limit': 5}),
                ToolRow(
                  use: use('Edit', const {'file_path': '/a/b.dart', 'old_string': 'x', 'new_string': 'y'}),
                  result: done,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    for (final t in ['찾기', 'func main', '대소문자 무시', 'query', 'rate limits', 'limit']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    expect(find.textContaining('{', findRichText: true), findsNothing, reason: 'no JSON');
    // A short edit shows open.
    expect(find.textContaining('+ y', findRichText: true), findsOneWidget);
    expect(
      find.textContaining('has been updated', findRichText: true),
      findsNothing,
      reason: 'said by the diff already',
    );
  });

  // Claude Code 2.1.332 at 72 columns: cells wrapped over lines.
  test('a drawn table with wrapped cells becomes one row per row', () {
    const screen = '''┌──────────┬──────────────┬──────────────┐
│ Language │    Typing    │   Memory     │
│          │              │  management  │
├──────────┼──────────────┼──────────────┤
│          │ Static,      │ Concurrent   │
│ Go       │ structural   │ tracing      │
│          │ interfaces   │ garbage      │
│          │              │ collector    │
├──────────┼──────────────┼──────────────┤
│          │ Dynamic,     │ Reference    │
│ Python   │ strong       │ counting     │
└──────────┴──────────────┴──────────────┘
Pick one.''';
    expect(
      screenToMarkdown(screen),
      '| Language | Typing | Memory management |\n'
      '| --- | --- | --- |\n'
      '| Go | Static, structural interfaces | Concurrent tracing garbage collector |\n'
      '| Python | Dynamic, strong | Reference counting |\n'
      '\n'
      'Pick one.',
    );
  });

  // And at 50 columns: the table as records.
  test('a table drawn as records becomes a table again', () {
    const screen = '''Language: Go
Typing: Static, strong, structural interfaces
Memory management: Concurrent garbage
  collector
────────────────────────────────────────
Language: Rust
Typing: Static, strong, with inference
Memory management: Ownership and borrow
  checking
────────────────────────────────────────
Language: Python
Typing: Dynamic, strong, optional hints
Memory management: Reference counting plus GC
Note: all three are fine.''';
    final md = screenToMarkdown(screen);
    expect(
      md,
      startsWith(
        '| Language | Typing | Memory management |\n'
        '| --- | --- | --- |\n'
        '| Go | Static, strong, structural interfaces | Concurrent garbage collector |\n'
        '| Rust | Static, strong, with inference | Ownership and borrow checking |\n'
        '| Python | Dynamic, strong, optional hints | Reference counting plus GC |\n',
      ),
    );
    expect(md, endsWith('Note: all three are fine.'), reason: 'after the table, not in it');
    // "Name: value" lines with no rule between them stay lines.
    expect(screenToMarkdown('Status: done\nOwner: Bob'), isNot(contains('| --- |')));
  });

  // The selection highlight is drawn under the text: an opaque background
  // on inline code would hide it there.
  testWidgets('inline code lets a selection show through', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: MarkdownText('a `code` b')),
      ),
    );
    Color? bg;
    tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((span) {
      if (span is TextSpan && span.text == 'code') bg = span.style?.backgroundColor;
      return true;
    });
    expect(bg, isNotNull);
    expect(bg!.a, lessThan(0.5));
  });

  testWidgets("an Agent call shows its subagent's progress, and opens it", (tester) async {
    AgentInfo? opened;
    final use = TimelineEvent(
      seq: 1,
      kind: EventKind.toolUse,
      toolName: 'Agent',
      toolUseId: 'toolu_a',
      input: {'description': 'Find the handler', 'prompt': 'Look for it', 'subagent_type': 'Explore'},
    );
    final agent = AgentInfo(id: 'a1', type: 'Explore', toolUseId: 'toolu_a', running: true, activity: 'Read server.go');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: ChatActions(
            onRewind: null,
            agents: [agent],
            onOpenAgent: (a) => opened = a,
            child: ToolRow(use: use),
          ),
        ),
      ),
    );
    expect(find.text('Explore'), findsOneWidget);
    expect(find.text('Read server.go'), findsOneWidget);
    await tester.tap(find.byType(InkWell).first);
    await tester.pump();
    await tester.tap(find.text('진행 상황 보기'));
    expect(opened, agent);
  });
}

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
}

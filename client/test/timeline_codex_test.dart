import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/inspector.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

TimelineEvent use(int seq, String id, String name, Map<String, dynamic> input) =>
    TimelineEvent(seq: seq, kind: EventKind.toolUse, toolUseId: id, toolName: name, input: input);

TimelineEvent result(int seq, String id, {String text = '', Map<String, dynamic>? input, bool isError = false}) =>
    TimelineEvent(seq: seq, kind: EventKind.toolResult, toolUseId: id, text: text, input: input, isError: isError);

void main() {
  test('Codex patches count their lines', () {
    expect(
      toolLineCounts('ApplyPatch', {
        'file_path': '/w/a.txt',
        'diff': '--- a/a.txt\n+++ b/a.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n+2b\n three\n',
      }),
      (2, 1),
    );
    expect(toolLineCounts('ApplyPatch', {'file_path': '/w/old.txt', 'delete': true, 'content': 'gone\nbye\n'}), (0, 2));
    expect(toolLineCounts('ApplyPatch', {'file_path': '/w/e.txt', 'delete': true, 'content': ''}), (0, 0));
  });

  test('the inspector lists files Codex patched', () {
    final events = [
      use(1, 'x#0', 'ApplyPatch', {'file_path': '/w/a.txt', 'diff': '@@ -1 +1 @@\n-two\n+TWO\n'}),
      use(2, 'x#1', 'ApplyPatch', {'file_path': '/w/old.txt', 'delete': true, 'content': 'gone\nbye\n'}),
      use(3, 'x#2', 'Write', {'file_path': '/w/b.txt', 'content': 'bye\n'}),
      use(4, 'y#0', 'ApplyPatch', {'file_path': '/w/c.txt', 'diff': '@@\n-c\n+C\n'}),
    ];
    final results = {
      'x#0': result(5, 'x#0'),
      'x#1': result(6, 'x#1'),
      'x#2': result(7, 'x#2'),
      'y#0': result(8, 'y#0', text: 'failed', isError: true),
    };
    final files = fileChanges(events, results);
    expect(files.map((f) => f.path), ['/w/a.txt', '/w/old.txt', '/w/b.txt']);
    expect((files[0].added, files[0].removed), (1, 1));
    expect((files[1].added, files[1].removed), (0, 2));
    expect((files[2].added, files[2].removed), (1, 0));
  });

  test('Codex patches read as one line each', () {
    expect(toolSummary('ApplyPatch', {'file_path': '/w/a.txt', 'diff': ''}), '/w/a.txt');
    expect(
      toolSummary('ApplyPatch', {'file_path': '/root/p/src/lib/m.txt', 'move_path': '/root/p/src/lib/n.txt'}),
      '…/src/lib/m.txt → …/src/lib/n.txt',
    );
    expect(toolSummary('ImageGeneration', {'prompt': 'a red boat', 'path': '/w/boat.png'}), 'a red boat');
    expect(toolSummary('mcp__docs__search', {'q': 'flutter'}), 'flutter');
  });

  test('a Codex script whose items show leaves its own row out', () {
    final events = [
      use(1, 'call_1', 'exec', {'input': 'text(await tools.apply_patch("…"))'}),
      use(2, 'exec-1#0', 'Write', {'file_path': '/w/b.txt', 'content': 'bye\n'}),
      result(3, 'exec-1#0'),
      result(4, 'call_1', text: 'Script completed', input: {'codexItems': 1}),
      use(5, 'call_2', 'Bash', {'command': 'cat b.txt'}),
      result(6, 'call_2', text: 'bye\n'),
    ];
    final results = {for (final e in events.where((e) => e.kind == EventKind.toolResult)) e.toolUseId!: e};
    final items = buildItems(events, results);
    final tools = items.whereType<ToolItem>().toList();
    expect(tools.map((t) => t.use?.toolUseId), ['exec-1#0', 'call_2']);
    expect(tools.first.result?.toolUseId, 'exec-1#0');
  });

  testWidgets('a unified diff draws its lines', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: UnifiedDiffView(diff: '@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n')),
      ),
    );
    expect(find.text('@@ -1,3 +1,3 @@'), findsOneWidget);
    expect(find.text('-two'), findsOneWidget);
    expect(find.text('+TWO'), findsOneWidget);
    expect(find.text(' three'), findsOneWidget);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ToolInputView(
              name: 'ApplyPatch',
              input: const {'file_path': '/w/old.txt', 'delete': true, 'content': 'gone\n'},
            ),
          ),
        ),
      ),
    );
    expect(find.textContaining('삭제', findRichText: true), findsOneWidget);
  });
}

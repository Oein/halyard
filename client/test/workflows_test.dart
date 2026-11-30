import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';
import 'package:remote_cl/ui/workflows.dart';

final _run = WorkflowRun.fromJson({
  'id': 'wf_aaa-111',
  'name': 'cost-research',
  'description': 'Price it out',
  'toolUseId': 'toolu_1',
  'phases': ['Research', 'Verify'],
  'phase': 'Verify',
  'done': 3,
  'total': 4,
  'running': true,
  'startedAt': '2026-11-29T18:20:47Z',
  'tokens': 848564,
  'agents': [
    {'id': 'a1', 'description': 'research:aws', 'phase': 'Research', 'running': false, 'tokens': 120000},
    {'id': 'a2', 'description': 'verify:aws', 'phase': 'Verify', 'running': true, 'activity': 'Read prices.md'},
  ],
});

void main() {
  test('a run reads as its terminal shows it', () {
    expect(tokenCount(848564), '848.6k');
    expect(tokenCount(1025845), '1.0m');
    expect(tokenCount(950), '950');
    expect(runLine(_run, now: DateTime.utc(2026, 11, 29, 18, 44, 3)), '3/4 · 23분 16초 · 848.6k 토큰');
    final (name, desc, phases) = workflowMeta(
      "export const meta = {\n  name: 'cost-research',\n  description: \"Price it\",\n  phases: [{ title: 'Research' }, { title: `Verify` }],\n}\nphase('x')",
    );
    expect(name, 'cost-research');
    expect(desc, 'Price it');
    expect(phases, ['Research', 'Verify']);
    // Another quote inside a string does not end it.
    final (_, desc2, phases2) = workflowMeta(
      "export const meta = { name: 'x', description: \"Claude's review\", phases: [{ title: \"It's done\" }] }",
    );
    expect(desc2, "Claude's review");
    expect(phases2, ["It's done"]);
  });

  testWidgets('the Workflow call shows its run, not its script, and opens it', (tester) async {
    WorkflowRun? opened;
    final use = TimelineEvent(
      seq: 1,
      kind: EventKind.toolUse,
      toolName: 'Workflow',
      toolUseId: 'toolu_1',
      input: {
        'script':
            "export const meta = { name: 'cost-research', description: 'Price it out', phases: [{title: 'Research'}] }",
      },
    );
    final launch = TimelineEvent(
      seq: 2,
      kind: EventKind.toolResult,
      toolUseId: 'toolu_1',
      text: 'Workflow launched in background. Task ID: w1\nRun ID: wf_aaa-111\nScript file: /x/y.js',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: ChatActions(
            onRewind: null,
            workflows: [_run],
            onOpenWorkflow: (r) => opened = r,
            child: ToolRow(use: use, result: launch),
          ),
        ),
      ),
    );
    expect(find.text('cost-research'), findsOneWidget);
    expect(find.textContaining('3/4 ·'), findsOneWidget);
    expect(find.textContaining('Verify'), findsOneWidget, reason: 'its phase');
    await tester.tap(find.text('cost-research'));
    await tester.pump();
    expect(find.textContaining('Task ID'), findsNothing, reason: 'the launch text is left out');
    await tester.tap(find.text('단계와 에이전트 4개 보기'));
    expect(opened, _run);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("a short run line leaves the bar's chevron at its right edge", (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final use = TimelineEvent(
      seq: 1,
      kind: EventKind.toolUse,
      toolName: 'Workflow',
      toolUseId: 'toolu_1',
      input: {'script': "export const meta = { name: 'ui-pass', description: 'x' }"},
    );
    final launch = TimelineEvent(
      seq: 2,
      kind: EventKind.toolResult,
      toolUseId: 'toolu_1',
      text: 'Workflow launched in background. Task ID: w1\nRun ID: wf_aaa-111',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: ChatActions(
            onRewind: null,
            workflows: [_run],
            onOpenWorkflow: (_) {},
            child: ToolRow(use: use, result: launch),
          ),
        ),
      ),
    );
    final bar = tester.getRect(find.byType(ToolRow));
    final chevron = tester.getRect(find.byType(FoldChevron).first);
    expect(bar.right - chevron.right, lessThan(30), reason: 'no empty half before the chevron');
    // The run line sits just before it.
    final line = tester.getRect(find.textContaining('3/4 ·'));
    expect(chevron.left - line.right, lessThan(20));
  });
}

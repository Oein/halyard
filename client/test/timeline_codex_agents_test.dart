import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

void main() {
  test('Codex subagent tools read as one line each', () {
    expect(toolSummary('Agent', {'description': 'counter', 'subagent_type': 'codex', 'prompt': ''}), 'counter');
    expect(toolSummary('AgentWait', {}), '서브에이전트를 기다립니다');
    expect(toolSummary('AgentList', {}), '서브에이전트 목록');
    expect(toolSummary('AgentMessage', {'to': '/root/counter'}), '→ /root/counter');
    expect(toolSummary('AgentStop', {'to': '/root/slow'}), '/root/slow 멈춤');
  });

  testWidgets('agent message cards show full bodies or an encrypted status when opened', (tester) async {
    final messages = [
      TimelineEvent(
        seq: 1,
        kind: EventKind.toolUse,
        toolName: 'AgentMessage',
        toolUseId: 'out',
        input: {'to': '/root/check', 'message': 'First line\nSecond line'},
      ),
      TimelineEvent(seq: 2, kind: EventKind.toolResult, toolUseId: 'out'),
      TimelineEvent(
        seq: 3,
        kind: EventKind.task,
        input: {'agentMessage': {'from': '/root/check', 'to': '/root', 'message': 'Reply\nMore detail'}},
      ),
      TimelineEvent(
        seq: 4,
        kind: EventKind.toolUse,
        toolName: 'AgentMessage',
        toolUseId: 'encrypted',
        input: {'to': '/root/other', 'encrypted': true},
      ),
      TimelineEvent(seq: 5, kind: EventKind.toolResult, toolUseId: 'encrypted'),
    ];
    final items = buildItems(messages, {'out': messages[1], 'encrypted': messages[4]});
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: Column(children: [for (final item in items) TimelineTile(item)])),
    ));

    expect(find.text('First line\nSecond line'), findsNothing);
    await tester.tap(find.text('→ /root/check'));
    await tester.pumpAndSettle();
    expect(find.text('First line\nSecond line'), findsOneWidget);
    expect(find.text('(출력 없음)'), findsNothing);

    await tester.tap(find.text('/root/check → /root'));
    await tester.pumpAndSettle();
    expect(find.text('Reply\nMore detail'), findsOneWidget);

    await tester.tap(find.text('→ /root/other'));
    await tester.pumpAndSettle();
    expect(find.text('Codex 기록에 암호화된 본문만 있습니다.'), findsOneWidget);
  });

  testWidgets('Codex queue previews distinguish held and next-turn prompts', (tester) async {
    final info = SessionInfo.fromJson({
      'id': 'queue',
      'agent': 'codex',
      'held': ['Check the build'],
      'codexQueue': ['Then update the tests'],
    });
    final items = buildItems([], {}, codexHeld: info.codexHeld, codexQueue: info.codexQueue);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: Column(children: [for (final item in items) TimelineTile(item)])),
    ));
    expect(find.text('Check the build'), findsOneWidget);
    expect(find.text('대기 중 · 다음 도구 호출 후 반영'), findsOneWidget);
    expect(find.text('Then update the tests'), findsOneWidget);
    expect(find.text('대기 중 · Codex 다음 턴'), findsOneWidget);
  });

  test('a Codex session lists its subagents', () {
    final info = SessionInfo.fromJson({
      'id': 's1',
      'cwd': '/w',
      'title': 't',
      'state': 'working',
      'agent': 'codex',
      'transcriptId': 'rollout-2026-12-01T16-48-25-01a2327a_01a23281.jsonl',
      'agents': [
        {
          'id': '01a2327c-a54d-7072-a4d5-8a8d8c33bebc',
          'type': 'Banach',
          'description': 'counter',
          'toolUseId': 'call_2aa5',
          'running': true,
          'startedAt': '2026-12-01T16:42:39Z',
          'updatedAt': '2026-12-01T16:42:43Z',
          'activity': 'Bash wc -l a.txt',
          'tools': 1,
        },
        {'id': '01a2327c-ae13-7293-a92d-5628c34fda96', 'type': 'subagent', 'description': 'lister', 'running': false},
      ],
    });
    expect(info.agents, hasLength(2));
    final a = info.agents.first;
    expect(a.type, 'Banach');
    expect(a.description, 'counter');
    expect(a.toolUseId, 'call_2aa5');
    expect(a.running, isTrue);
    expect(a.activity, 'Bash wc -l a.txt');
    expect(a.tools, 1);
    expect(info.agents.last.running, isFalse);
    expect(info.transcriptId, startsWith('rollout-'));
  });

  test('history lists Codex threads with their agent', () {
    final h = HistoryEntry.fromJson({
      'claudeSessionId': '01a232d4-ff21-70e1-a200-1f8e1418d81c',
      'title': 'Reply with just the word: one',
      'known': false,
      'agent': 'codex',
      'path': '/root/.codex/sessions/2026/12/01/rollout.jsonl',
    });
    expect(h.agent, 'codex');
    expect(h.path, endsWith('rollout.jsonl'));
    expect(HistoryEntry.fromJson({'claudeSessionId': 'x', 'known': true}).agent, isNull);
  });
}

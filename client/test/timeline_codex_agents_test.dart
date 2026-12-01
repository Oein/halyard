import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/timeline.dart';

void main() {
  test('Codex subagent tools read as one line each', () {
    expect(toolSummary('Agent', {'description': 'counter', 'subagent_type': 'codex', 'prompt': ''}), 'counter');
    expect(toolSummary('AgentWait', {}), '서브에이전트를 기다립니다');
    expect(toolSummary('AgentList', {}), '서브에이전트 목록');
    expect(toolSummary('AgentMessage', {'to': '/root/counter'}), '→ /root/counter');
    expect(toolSummary('AgentStop', {'to': '/root/slow'}), '/root/slow 멈춤');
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

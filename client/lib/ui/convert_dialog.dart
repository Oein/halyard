import 'package:flutter/material.dart';

import '../core/models.dart';
import 'agent_icon.dart';
import 'widgets.dart';

/// The agents whose conversations the server can convert from, and to.
const convertibleSources = {'claude', 'codex', 'pi', 'antigravity'};
const convertibleTargets = ['claude', 'codex', 'pi'];

/// The agents a session of [source] (null: Claude Code) can be converted to on this server.
List<CodingAgent> convertTargets(List<CodingAgent> agents, String? source) {
  final from = source == null || source.isEmpty ? 'claude' : source;
  if (!convertibleSources.contains(from)) return const [];
  return [
    for (final a in agents)
      if (a.installed && a.id != from && convertibleTargets.contains(a.id)) a,
  ];
}

/// Asks which agent goes on with the conversation; null when called off.
Future<String?> showConvertDialog(BuildContext context, List<CodingAgent> targets) => showAppDialog<String>(
  context: context,
  builder: (context) => AlertDialog(
    scrollable: true,
    titlePadding: dialogTitlePadding(context),
    contentPadding: dialogContentPadding(context),
    title: const DialogTitle('다른 에이전트로 이어가기'),
    content: SizedBox(
      width: 380,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '대화를 옮긴 새 세션을 같은 폴더에 만듭니다. 지금 세션은 그대로 남습니다.\n'
            '대상 에이전트에 없는 도구 호출과 생각은 글로 옮겨지고, 이미지는 빠집니다.',
          ),
          const SizedBox(height: 12),
          for (final a in targets)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: AgentIcon(a.id, size: 20),
              title: Text(a.name),
              onTap: () => Navigator.pop(context, a.id),
            ),
        ],
      ),
    ),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소'))],
  ),
);

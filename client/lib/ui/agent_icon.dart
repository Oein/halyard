// Coding agents' icons: their sites' favicons, as Orca shows them.
import 'package:flutter/material.dart';

import '../state/server_conn.dart';
import 'theme.dart';

/// The site each agent's icon comes from.
const _domains = <String, String>{
  'claude': 'claude.ai',
  'codex': 'openai.com',
  'antigravity': 'antigravity.google',
  'opencode': 'opencode.ai',
  'cursor': 'cursor.com',
  'copilot': 'github.com',
  'qwen-code': 'qwenlm.github.io',
  'droid': 'factory.ai',
  'grok': 'x.ai',
  'kimi': 'moonshot.cn',
  'kiro': 'kiro.dev',
  'amp': 'ampcode.com',
  'aider': 'aider.chat',
  'goose': 'goose-docs.ai',
  'crush': 'charm.sh',
  'cline': 'cline.bot',
  'aug': 'augmentcode.com',
  'continue': 'continue.dev',
  'kilo': 'kilocode.ai',
  'mistral-vibe': 'mistral.ai',
  'codebuddy': 'codebuddy.ai',
  'qoder': 'qoder.com',
  'trae': 'www.trae.cn',
  'devin': 'devin.ai',
  'hermes': 'nousresearch.com',
  'codebuff': 'codebuff.com',
};

/// Agent [id]'s icon, [size] square; a robot where it has none or it does
/// not load.
class AgentIcon extends StatelessWidget {
  const AgentIcon(this.id, {super.key, this.size = 14});
  final String? id;
  final double size;

  @override
  Widget build(BuildContext context) {
    final fallback = Icon(Icons.smart_toy_outlined, size: size, color: Palette.of(context).muted);
    final domain = _domains[id ?? 'claude'];
    if (domain == null) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(size / 5),
      child: Image.network(
        'https://www.google.com/s2/favicons?domain=$domain&sz=64',
        width: size,
        height: size,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }
}

/// The agent of a session as sentences name it: Claude Code's sessions
/// say "Claude" ([short]) or "Claude Code", the others their own name, so
/// a Codex session does not say Claude is starting.
String agentName(ServerConn? conn, String? agent, {bool short = false}) {
  if (agent == null || agent == 'claude') return short ? 'Claude' : 'Claude Code';
  return conn?.agentById(agent)?.name ?? (agent == 'codex' ? 'Codex' : agent);
}

/// [word] with the particle that follows its last sound: [withFinal]
/// after a final consonant (을, 이, 은, 과), [withoutFinal] otherwise (를, 가,
/// 는, 와). Latin names go by how they are read: 코덱스를, 클로드가, 그록을.
String josa(String word, String withFinal, String withoutFinal) {
  final w = word.trim();
  if (w.isEmpty) return '$w$withoutFinal';
  final last = w.codeUnitAt(w.length - 1);
  bool hasFinal;
  if (last >= 0xAC00 && last <= 0xD7A3) {
    hasFinal = (last - 0xAC00) % 28 != 0;
  } else {
    // The agents whose names end in a consonant when read in Korean.
    hasFinal = const {'copilot', 'grok', 'cline'}.contains(w.split(' ').last.toLowerCase());
  }
  return '$w${hasFinal ? withFinal : withoutFinal}';
}

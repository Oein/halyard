// Coding agents' icons: their sites' favicons, as Orca shows them.
import 'package:flutter/material.dart';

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

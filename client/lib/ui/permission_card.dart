import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'timeline.dart';
import 'widgets.dart';

/// A pending permission request, AskUserQuestion, or folder trust prompt.
class PermissionCard extends StatelessWidget {
  const PermissionCard({super.key, required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      color: t.colorScheme.tertiaryContainer.withValues(alpha: 0.55),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: t.colorScheme.tertiary.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: switch (req.kind) {
          'question' => _QuestionForm(ctl: ctl, req: req),
          'trust' => _Trust(ctl: ctl, req: req),
          _ => _ToolPermission(ctl: ctl, req: req),
        },
      ),
    );
  }
}

class _Trust extends StatelessWidget {
  const _Trust({required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Trust this folder?', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        Text('Claude Code will be able to read, edit and run files in ${ctl.info?.cwd ?? 'this folder'}.'),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: () => guard(context, () => ctl.respond(req, behavior: 'allow')),
              child: const Text('Trust'),
            ),
            OutlinedButton(
              onPressed: () => guard(context, () => ctl.respond(req, behavior: 'deny')),
              child: const Text('Exit'),
            ),
          ],
        ),
      ],
    );
  }
}

/// Words for one of Claude Code's permission suggestions.
String suggestionLabel(Map<String, dynamic> s) {
  switch (s['type']) {
    case 'setMode':
      return switch (s['mode']) {
        'acceptEdits' => 'Allow, and accept edits from now on',
        'bypassPermissions' => 'Allow, and stop asking',
        'plan' => 'Allow, then plan mode',
        final m => 'Allow, then switch to $m',
      };
    case 'addRules':
      final rules = [
        for (final r in (s['rules'] as List? ?? const []))
          if (r is Map) r['ruleContent'] != null ? '${r['toolName']}(${r['ruleContent']})' : '${r['toolName']}',
      ];
      final where = s['destination'] == 'session' ? ' this session' : '';
      return 'Always allow${where.isEmpty ? '' : where}: ${rules.join(', ')}';
    case 'addDirectories':
      return 'Allow access to ${(s['directories'] as List? ?? const []).join(', ')}';
  }
  return 'Allow and remember';
}

class _ToolPermission extends StatefulWidget {
  const _ToolPermission({required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  State<_ToolPermission> createState() => _ToolPermissionState();
}

class _ToolPermissionState extends State<_ToolPermission> {
  bool _busy = false;
  bool _denying = false;
  final _reason = TextEditingController();

  Future<void> _respond(String behavior, {String? message, int? suggestion}) async {
    setState(() => _busy = true);
    await guard(
      context,
      () => widget.ctl.respond(widget.req, behavior: behavior, message: message, applySuggestion: suggestion),
    );
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final r = widget.req;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(toolIcon(r.toolName), size: 18, color: t.colorScheme.tertiary),
            const SizedBox(width: 8),
            Expanded(child: Text('Allow ${r.toolName ?? 'this tool'}?', style: t.textTheme.titleSmall)),
          ],
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260),
          child: SingleChildScrollView(
            child: ToolInputView(name: r.toolName, input: r.input ?? const {}),
          ),
        ),
        const SizedBox(height: 10),
        if (_denying) ...[
          TextField(
            controller: _reason,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Tell Claude why, or what to do instead (optional)',
              isDense: true,
            ),
            onSubmitted: (v) => _respond('deny', message: v),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: t.colorScheme.error),
                onPressed: _busy ? null : () => _respond('deny', message: _reason.text),
                child: const Text('Deny'),
              ),
              TextButton(onPressed: () => setState(() => _denying = false), child: const Text('Back')),
            ],
          ),
        ] else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(onPressed: _busy ? null : () => _respond('allow'), child: const Text('Allow')),
              for (final (i, s) in r.suggestions.indexed)
                OutlinedButton(
                  onPressed: _busy ? null : () => _respond('allow', suggestion: i),
                  child: Text(suggestionLabel(s)),
                ),
              OutlinedButton(
                onPressed: _busy ? null : () => setState(() => _denying = true),
                child: const Text('Deny…'),
              ),
              TextButton(onPressed: _busy ? null : () => _respond('terminal'), child: const Text('Answer in terminal')),
            ],
          ),
      ],
    );
  }
}

class _QuestionForm extends StatefulWidget {
  const _QuestionForm({required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  State<_QuestionForm> createState() => _QuestionFormState();
}

class _QuestionFormState extends State<_QuestionForm> {
  final Map<String, Set<String>> _picked = {};
  final Map<String, TextEditingController> _other = {};
  bool _busy = false;

  TextEditingController _otherFor(String q) => _other.putIfAbsent(q, TextEditingController.new);

  Map<String, String>? _answers(List<Question> qs) {
    final out = <String, String>{};
    for (final q in qs) {
      final custom = _otherFor(q.question).text.trim();
      final picked = {...?_picked[q.question], if (custom.isNotEmpty) custom};
      if (picked.isEmpty) return null;
      out[q.question] = picked.join(', ');
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final qs = widget.req.questions;
    final answers = _answers(qs);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.help_outline, size: 18, color: t.colorScheme.tertiary),
            const SizedBox(width: 8),
            Text('Claude is asking', style: t.textTheme.titleSmall),
          ],
        ),
        for (final q in qs) ...[
          const SizedBox(height: 12),
          if (q.header.isNotEmpty) Text(q.header.toUpperCase(), style: t.textTheme.labelSmall),
          Text(q.question, style: t.textTheme.bodyLarge),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final o in q.options)
                Tooltip(
                  message: o.description,
                  child: FilterChip(
                    label: Text(o.label),
                    selected: _picked[q.question]?.contains(o.label) ?? false,
                    onSelected: (on) => setState(() {
                      final set = _picked.putIfAbsent(q.question, () => {});
                      if (!q.multiSelect) set.clear();
                      on ? set.add(o.label) : set.remove(o.label);
                    }),
                  ),
                ),
            ],
          ),
          for (final o in q.options.where((o) => _picked[q.question]?.contains(o.label) ?? false))
            if (o.description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(o.description, style: t.textTheme.bodySmall),
              ),
          const SizedBox(height: 6),
          TextField(
            controller: _otherFor(q.question),
            decoration: const InputDecoration(labelText: 'Other answer', isDense: true),
            onChanged: (_) => setState(() {}),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: _busy || answers == null
                  ? null
                  : () async {
                      setState(() => _busy = true);
                      await guard(context, () => widget.ctl.respond(widget.req, behavior: 'allow', answers: answers));
                      if (mounted) setState(() => _busy = false);
                    },
              child: const Text('Answer'),
            ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => guard(
                      context,
                      () => widget.ctl.respond(widget.req, behavior: 'deny', message: 'The user declined to answer.'),
                    ),
              child: const Text('Skip'),
            ),
          ],
        ),
      ],
    );
  }
}

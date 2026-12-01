import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'agent_icon.dart';
import 'theme.dart';
import 'timeline.dart';
import 'widgets.dart';

/// A pending permission request, AskUserQuestion, folder trust prompt, or
/// a menu Claude Code shows only in its terminal, docked above the composer.
class PermissionCard extends StatelessWidget {
  const PermissionCard({super.key, required this.ctl, required this.req, this.compact = false});
  final SessionController ctl;
  final PermissionRequest req;

  /// Phone layout: full-width buttons.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(p.amberSoft, p.panel),
        border: Border.all(color: p.amberLine),
        borderRadius: BorderRadius.circular(10),
      ),
      child: switch (req.kind) {
        'question' => _QuestionForm(ctl: ctl, req: req),
        'trust' => _Trust(ctl: ctl, req: req),
        'menu' when req.input?['kind'] == 'plan' => _PlanMenu(ctl: ctl, req: req),
        'menu' => _Menu(ctl: ctl, req: req),
        _ => _ToolPermission(ctl: ctl, req: req, compact: compact),
      },
    );
  }
}

/// Claude Code is asking in its own terminal UI: the request outlived
/// rcld's hook (rcld restarted, or permissionTimeoutSec ran out), so only
/// the terminal can answer it.
class TerminalPromptCard extends StatelessWidget {
  const TerminalPromptCard({super.key, this.onOpen});

  /// Null while the terminal is already showing.
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(p.amberSoft, p.panel),
        border: Border.all(color: p.amberLine),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(context, Icons.terminal, '터미널에서 답을 기다리고 있습니다'),
          const SizedBox(height: 6),
          Text(
            onOpen == null
                ? '이 요청은 앱으로 넘어오지 못해 Claude Code 터미널 화면에만 떠 있습니다. 아래 터미널에서 답하세요.'
                : '이 요청은 앱으로 넘어오지 못해 Claude Code 터미널 화면에만 떠 있습니다. 터미널을 열어 답하세요.',
          ),
          if (onOpen != null) ...[
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: onOpen,
              icon: const Icon(Icons.terminal, size: 16),
              label: const Text('터미널 열기'),
            ),
          ],
        ],
      ),
    );
  }
}

Widget _title(BuildContext context, IconData icon, String text, [String? sub]) {
  final p = Palette.of(context);
  return Row(
    children: [
      Icon(icon, size: 16, color: p.amber),
      const SizedBox(width: 8),
      Flexible(
        child: Text(text, style: const TextStyle(fontWeight: FontWeight.w600)),
      ),
      if (sub != null) ...[
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            sub,
            style: TextStyle(color: p.muted),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ],
  );
}

/// A choice Claude Code drew in its terminal (/model, a command asking how
/// to go on), read off the screen: picking an option moves the terminal's
/// cursor there and presses Enter.
class _Menu extends StatefulWidget {
  const _Menu({required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  State<_Menu> createState() => _MenuState();
}

class _MenuState extends State<_Menu> {
  int? _busy;

  Future<void> _answer(String behavior, [int? option]) async {
    setState(() => _busy = option ?? 0);
    await guard(context, () => widget.ctl.respond(widget.req, behavior: behavior, option: option));
    if (mounted) setState(() => _busy = null);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final m = widget.req.input ?? const {};
    final options = [
      for (final o in (m['options'] as List? ?? const []))
        if (o is Map) o,
    ];
    final selected = m['selected'] as int?;
    final body = m['body'] as String? ?? '';
    final more = m['more'] as String? ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, Icons.list_alt, m['title'] as String? ?? '선택'),
        if (body.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(body, style: TextStyle(fontSize: 12.5, color: p.muted)),
        ],
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final o in options)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    // The option's own Material carries its fill, so the
                    // theme's translucent hover shows over it (accentSoft too).
                    child: Material(
                      color: o['number'] == selected ? p.accentSoft : p.panel,
                      shape: RoundedRectangleBorder(
                        borderRadius: rowRadius,
                        side: BorderSide(color: o['number'] == selected ? p.accentLine : p.border),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: _busy != null ? null : () => _answer('allow', o['number'] as int),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 24,
                                child: _busy == o['number']
                                    ? const Align(alignment: Alignment.centerLeft, child: Spinner(size: 12))
                                    : Text('${o['number']}.', style: mono(context, color: p.muted)),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('${o['label']}', style: const TextStyle(fontWeight: FontWeight.w500)),
                                    if ((o['description'] as String? ?? '').isNotEmpty)
                                      Text(o['description'] as String, style: TextStyle(fontSize: 12, color: p.muted)),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (more.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text('$more · 나머지는 터미널에서 고를 수 있습니다', style: TextStyle(fontSize: 12, color: p.muted)),
          ),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: Text('터미널 화면에만 뜬 선택지입니다', style: TextStyle(fontSize: 11.5, color: p.muted)),
            ),
            TextButton(onPressed: _busy != null ? null : () => _answer('deny'), child: const Text('취소 (Esc)')),
          ],
        ),
      ],
    );
  }
}

/// Approving the plan Claude wrote in plan mode. Claude Code asks this only
/// in its terminal, so it comes as a menu: the plan itself is the
/// ExitPlanMode call's input.
class _PlanMenu extends StatefulWidget {
  const _PlanMenu({required this.ctl, required this.req});
  final SessionController ctl;
  final PermissionRequest req;

  @override
  State<_PlanMenu> createState() => _PlanMenuState();
}

class _PlanMenuState extends State<_PlanMenu> {
  int? _busy;
  final _feedback = TextEditingController();

  @override
  void dispose() {
    _feedback.dispose();
    super.dispose();
  }

  Future<void> _answer(String behavior, [int? option, String? message]) async {
    setState(() => _busy = option ?? 0);
    await guard(context, () => widget.ctl.respond(widget.req, behavior: behavior, option: option, message: message));
    if (mounted) setState(() => _busy = null);
  }

  String? get _plan {
    for (final e in widget.ctl.events.reversed) {
      if (e.kind == EventKind.toolUse && e.toolName == 'ExitPlanMode') return e.input?['plan'] as String?;
    }
    return null;
  }

  static String _label(String l) => switch (l) {
    'Yes, and use auto mode' => '승인 · 자동 모드로 진행',
    'Yes, and auto-accept edits' => '승인 · 편집 자동 허용',
    'Yes, manually approve edits' => '승인 · 편집은 하나씩 허용',
    'Yes, and bypass permissions' => '승인 · 권한 묻지 않기',
    'No, keep planning' => '계속 계획하기',
    _ => l,
  };

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final m = widget.req.input ?? const {};
    final options = [
      for (final o in (m['options'] as List? ?? const []))
        if (o is Map) o,
    ];
    final input = options.where((o) => o['input'] == true).firstOrNull;
    final plan = _plan;
    void send() {
      final t = _feedback.text.trim();
      if (t.isEmpty || _busy != null || input == null) return;
      _answer('allow', input['number'] as int, t);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, Icons.checklist, '이 계획대로 진행할까요?'),
        if (plan != null && plan.isNotEmpty) ...[
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.border),
              ),
              child: SelectionArea(child: SingleChildScrollView(child: MarkdownText(plan))),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (i, o) in options.where((o) => o['input'] != true).indexed)
              (i == 0 ? FilledButton.new : OutlinedButton.new)(
                onPressed: _busy != null ? null : () => _answer('allow', o['number'] as int),
                child: _busy == o['number'] ? const Spinner(size: 12) : Text(_label('${o['label']}')),
              ),
          ],
        ),
        if (input != null) ...[
          const SizedBox(height: 8),
          TextField(
            controller: _feedback,
            minLines: 1,
            maxLines: 4,
            enabled: _busy == null,
            onSubmitted: (_) => send(),
            decoration: InputDecoration(
              isDense: true,
              hintText: '고칠 점을 알려주면 Claude가 계획을 다시 씁니다',
              suffixIcon: _busy == input['number']
                  ? SizedBox.square(
                      dimension: controlHeight,
                      child: const Center(child: Spinner(size: 14)),
                    )
                  : IconBtn(icon: Icons.send, tooltip: '보내기', onPressed: _busy != null ? null : send),
            ),
          ),
        ],
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(onPressed: _busy != null ? null : () => _answer('deny'), child: const Text('취소 (Esc)')),
        ),
      ],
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
        _title(context, Icons.folder_open_outlined, '이 폴더를 신뢰할까요?'),
        const SizedBox(height: 6),
        Text('Claude Code가 ${ctl.info?.cwd ?? '이 폴더'}의 파일을 읽고, 고치고, 실행할 수 있게 됩니다.'),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              onPressed: () => guard(context, () => ctl.respond(req, behavior: 'allow')),
              child: const Text('신뢰'),
            ),
            OutlinedButton(
              onPressed: () => guard(context, () => ctl.respond(req, behavior: 'deny')),
              child: const Text('종료'),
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
        'acceptEdits' => '허용하고 이후 편집 자동 허용',
        'bypassPermissions' => '허용하고 더 묻지 않기',
        'plan' => '허용하고 계획 모드로',
        final m => '허용하고 $m 모드로',
      };
    case 'addRules':
      final rules = [
        for (final r in (s['rules'] as List? ?? const []))
          if (r is Map) r['ruleContent'] != null ? '${r['toolName']}(${r['ruleContent']})' : '${r['toolName']}',
      ];
      return '항상 허용: ${rules.join(', ')}';
    case 'addDirectories':
      return '${(s['directories'] as List? ?? const []).join(', ')} 접근 허용';
  }
  return '허용하고 기억하기';
}

/// What the agent said of the tool call it asks about, shown above it:
/// Codex's reason for asking ("Do you want to allow this curl command to
/// access example.com?"), Claude Code's description of a command. Null
/// when there is none.
String? permissionSubtitle(PermissionRequest r) {
  final d = r.input?['description'];
  if (d is! String) return null;
  final t = d.trim();
  return t.isEmpty ? null : t;
}

class _ToolPermission extends StatefulWidget {
  const _ToolPermission({required this.ctl, required this.req, required this.compact});
  final SessionController ctl;
  final PermissionRequest req;
  final bool compact;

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
    final p = Palette.of(context);
    final r = widget.req;
    final title = switch (r.toolName) {
      'Bash' => 'Bash 실행을 허용할까요?',
      'Edit' || 'MultiEdit' || 'Write' => '파일 수정을 허용할까요?',
      'WebFetch' || 'WebSearch' => '웹 접근을 허용할까요?',
      final t => '${t ?? '도구'} 사용을 허용할까요?',
    };
    final allow = FilledButton(
      onPressed: _busy ? null : () => _respond('allow'),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('허용'),
          if (!widget.compact && isDesktop) ...[const SizedBox(width: 6), Kbd('$modKey⏎', color: p.onAccent)],
        ],
      ),
    );
    final deny = OutlinedButton(
      onPressed: _busy ? null : () => setState(() => _denying = true),
      child: const Text('거부…'),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, Icons.lock_outline, title, widget.ctl.info?.title),
        if (permissionSubtitle(r) case final sub?) ...[
          const SizedBox(height: 6),
          Text(sub, style: TextStyle(fontSize: 13, color: p.muted)),
        ],
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: p.code, borderRadius: BorderRadius.circular(6)),
            child: SingleChildScrollView(
              child: ToolInputView(name: r.toolName, input: r.input ?? const {}),
            ),
          ),
        ),
        const SizedBox(height: 10),
        if (_denying) ...[
          TextField(
            controller: _reason,
            autofocus: true,
            decoration: InputDecoration(
              hintText: '${agentName(widget.ctl.server, widget.ctl.info?.agent, short: true)}에게 이유나 대신 할 일을 알려주세요 (선택)',
            ),
            onSubmitted: (v) => _respond('deny', message: v),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: p.red),
                onPressed: _busy ? null : () => _respond('deny', message: _reason.text),
                child: const Text('거부'),
              ),
              TextButton(onPressed: () => setState(() => _denying = false), child: const Text('뒤로')),
            ],
          ),
        ] else if (widget.compact) ...[
          Row(
            children: [
              Expanded(child: SizedBox(height: 44, child: deny)),
              const SizedBox(width: 8),
              Expanded(child: SizedBox(height: 44, child: allow)),
            ],
          ),
          for (final (i, s) in r.suggestions.indexed)
            TextButton(
              onPressed: _busy ? null : () => _respond('allow', suggestion: i),
              child: Text(suggestionLabel(s)),
            ),
          TextButton(onPressed: _busy ? null : () => _respond('terminal'), child: const Text('터미널에서 답하기')),
        ] else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              allow,
              for (final (i, s) in r.suggestions.indexed)
                OutlinedButton(
                  onPressed: _busy ? null : () => _respond('allow', suggestion: i),
                  child: Text(suggestionLabel(s)),
                ),
              deny,
              TextButton(onPressed: _busy ? null : () => _respond('terminal'), child: const Text('터미널에서 답하기')),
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
    final p = Palette.of(context);
    final qs = widget.req.questions;
    final answers = _answers(qs);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _title(context, Icons.help_outline, 'Claude의 질문', widget.ctl.info?.title),
        for (final q in qs) ...[
          const SizedBox(height: 12),
          if (q.header.isNotEmpty) Text(q.header.toUpperCase(), style: Theme.of(context).textTheme.labelSmall),
          Text(q.question, style: const TextStyle(fontSize: 14)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final o in q.options)
                Tooltip(
                  message: o.description,
                  child: ChoiceChip(
                    label: Text(o.label),
                    selected: _picked[q.question]?.contains(o.label) ?? false,
                    showCheckmark: q.multiSelect,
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
                child: Text(o.description, style: TextStyle(fontSize: 12, color: p.muted)),
              ),
          const SizedBox(height: 8),
          TextField(
            controller: _otherFor(q.question),
            decoration: const InputDecoration(hintText: '직접 답하기'),
            onChanged: (_) => setState(() {}),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              onPressed: _busy || answers == null
                  ? null
                  : () async {
                      setState(() => _busy = true);
                      await guard(context, () => widget.ctl.respond(widget.req, behavior: 'allow', answers: answers));
                      if (mounted) setState(() => _busy = false);
                    },
              child: const Text('답하기'),
            ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => guard(
                      context,
                      () => widget.ctl.respond(widget.req, behavior: 'deny', message: 'The user declined to answer.'),
                    ),
              child: const Text('건너뛰기'),
            ),
          ],
        ),
      ],
    );
  }
}

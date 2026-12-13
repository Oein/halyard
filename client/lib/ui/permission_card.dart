import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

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
        // A guest without full access answers questions and approves nothing.
        _ when !ctl.server.fullAccess(ctl.info) => _OwnersToAnswer(req: req),
        'trust' => _Trust(ctl: ctl, req: req),
        'menu' when req.input?['kind'] == 'plan' => _PlanMenu(ctl: ctl, req: req),
        'menu' => _Menu(ctl: ctl, req: req),
        _ => _ToolPermission(ctl: ctl, req: req, compact: compact),
      },
    );
  }
}

/// A request this device may not answer: what is asked, and who can.
class _OwnersToAnswer extends StatelessWidget {
  const _OwnersToAnswer({required this.req});
  final PermissionRequest req;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final what = switch (req.kind) {
      'trust' => '폴더 신뢰 요청',
      'menu' => (req.input?['title'] as String?) ?? '선택 요청',
      _ => '${req.toolName ?? '도구'} 실행 승인 요청',
    };
    return Row(
      children: [
        Icon(Icons.lock_outline, size: 16, color: p.amber),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            '$what · 전체 권한이 있는 사람의 승인을 기다리는 중입니다.',
            style: TextStyle(fontSize: 12.5, color: p.text),
          ),
        ),
      ],
    );
  }
}

/// Claude Code is asking in its own terminal UI: the request outlived
/// sailboat's hook (sailboat restarted, or permissionTimeoutSec ran out), so only
/// the terminal can answer it.
class TerminalPromptCard extends StatelessWidget {
  const TerminalPromptCard({super.key, required this.agent, this.onOpen});

  final String agent;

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
                ? '$agent 터미널에서 응답할 수 있습니다. 아래 터미널에서 답하세요.'
                : '$agent 터미널에서 응답할 수 있습니다. 터미널을 열어 답하세요.',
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
  Widget title = Text(
    text,
    style: const TextStyle(fontWeight: FontWeight.w600),
    maxLines: 2,
    overflow: TextOverflow.ellipsis,
  );
  // Two lines hold any title of ours; a long one (a menu's) is read whole here.
  if (text.length > 60) title = Tooltip(message: text, waitDuration: rowTooltipWait, child: title);
  return Row(
    children: [
      Icon(icon, size: 16, color: p.amber),
      const SizedBox(width: 8),
      Flexible(child: title),
      if (sub != null) ...[
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            sub,
            style: TextStyle(color: p.muted),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ],
  );
}

/// A card's parts. Docked above the input its height is bounded, and then
/// the actions come first: pinned at the foot, never scrolled out of
/// sight. The header keeps its own height (up to a share), and the body
/// takes what is left, shrinking first. Unbounded (in a list of its own)
/// they stack.
class _CardLayout extends StatelessWidget {
  const _CardLayout({required this.header, this.body, required this.footer});
  final List<Widget> header;
  final Widget? body;
  final List<Widget> footer;

  @override
  Widget build(BuildContext context) {
    final head = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: header,
    );
    final foot = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: footer,
    );
    return LayoutBuilder(
      builder: (context, box) {
        if (!box.hasBoundedHeight) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [head, ?body, foot],
          );
        }
        return _CardParts(
          children: [
            SingleChildScrollView(child: head),
            body ?? const SizedBox.shrink(),
            SingleChildScrollView(child: foot),
          ],
        );
      },
    );
  }
}

/// Lays out a card's header, body and footer, in that order, within a
/// bounded height: the header at its own height up to [headerShare], the
/// footer at its own height in what that leaves (less a sliver for the
/// body), the body in the rest. Each part scrolls itself when cut.
class _CardParts extends MultiChildRenderObjectWidget {
  const _CardParts({required super.children}) : assert(children.length == 3);

  static const headerShare = 0.4;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCardParts();
}

class _CardPartData extends ContainerBoxParentData<RenderBox> {}

class _RenderCardParts extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CardPartData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CardPartData> {
  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CardPartData) child.parentData = _CardPartData();
  }

  @override
  void performLayout() {
    final c = constraints;
    final h = c.maxHeight;
    final width = c.hasBoundedWidth ? BoxConstraints.tightFor(width: c.maxWidth) : BoxConstraints(maxWidth: c.maxWidth);
    final header = firstChild!;
    final body = childAfter(header)!;
    final footer = childAfter(body)!;
    header.layout(width.copyWith(maxHeight: h * _CardParts.headerShare), parentUsesSize: true);
    final hh = header.size.height;
    // A sliver of the body stays, so a card cut short still shows it is there.
    final sliver = min(16.0, h * 0.08);
    footer.layout(width.copyWith(maxHeight: max(0.0, h - hh - sliver)), parentUsesSize: true);
    final fh = footer.size.height;
    body.layout(width.copyWith(maxHeight: max(0.0, h - hh - fh)), parentUsesSize: true);
    final bh = body.size.height;
    (header.parentData! as _CardPartData).offset = Offset.zero;
    (body.parentData! as _CardPartData).offset = Offset(0, hh);
    (footer.parentData! as _CardPartData).offset = Offset(0, hh + bh);
    final w = [header, body, footer].map((r) => r.size.width).reduce(max);
    size = c.constrain(Size(w, hh + bh + fh));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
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
    final recovery = m['kind'] == 'codex_thread_conflict';
    return _CardLayout(
      header: [
        _title(context, Icons.list_alt, m['title'] as String? ?? '선택'),
        if (body.isNotEmpty) ...[
          const SizedBox(height: 4),
          ClampedText(body, maxLines: 4, style: TextStyle(fontSize: 12.5, color: p.muted)),
        ],
      ],
      body: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          // Built as they scroll in: a menu read off the screen can run long.
          // Enough options fill the box anyway, so only a short list
          // measures them all to sit no taller than they are.
          child: ListView.builder(
            shrinkWrap: options.length <= 24,
            padding: EdgeInsets.zero,
            itemCount: options.length,
            itemBuilder: (context, i) {
              final o = options[i];
              final description = o['description'] as String? ?? '';
              return Padding(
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
                                Text(
                                  '${o['label']}',
                                  style: const TextStyle(fontWeight: FontWeight.w500),
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (description.isNotEmpty)
                                  Text(
                                    description,
                                    style: TextStyle(fontSize: 12, color: p.muted),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
      footer: [
        if (!recovery) ...[
          if (more.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '$more · 나머지는 터미널에서 고를 수 있습니다',
                style: TextStyle(fontSize: 12, color: p.muted),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  '터미널 화면에만 뜬 선택지입니다',
                  style: TextStyle(fontSize: 11.5, color: p.muted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(onPressed: _busy != null ? null : () => _answer('deny'), child: const Text('취소 (Esc)')),
            ],
          ),
        ],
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

    return _CardLayout(
      header: [_title(context, Icons.checklist, '이 계획대로 진행할까요?')],
      // The plan gives way first: the answers below it stay in sight.
      body: plan != null && plan.isNotEmpty
          ? Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ConstrainedBox(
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
            )
          : null,
      footer: [
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (i, o) in options.where((o) => o['input'] != true).indexed)
              (i == 0 ? FilledButton.new : OutlinedButton.new)(
                onPressed: _busy != null ? null : () => _answer('allow', o['number'] as int),
                child: _busy == o['number']
                    ? const Spinner(size: 12)
                    : Text(_label('${o['label']}'), maxLines: 2, overflow: TextOverflow.ellipsis),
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
              hintText: '계획에서 고칠 점을 알려주세요',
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
    return _CardLayout(
      header: [
        _title(context, Icons.folder_open_outlined, '이 폴더를 신뢰할까요?'),
        const SizedBox(height: 6),
        Text('${josa(agentName(ctl.server, ctl.info?.agent), '이', '가')} ${ctl.info?.cwd ?? '이 폴더'}의 파일을 읽고, 고치고, 실행할 수 있게 됩니다.'),
      ],
      footer: [
        const SizedBox(height: 8),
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

List<String> _suggestionItems(Map<String, dynamic> s) => switch (s['type']) {
  'addRules' => [
    for (final r in (s['rules'] as List? ?? const []))
      if (r is Map) r['ruleContent'] != null ? '${r['toolName']}(${r['ruleContent']})' : '${r['toolName']}',
  ],
  'addDirectories' => [for (final d in (s['directories'] as List? ?? const [])) '$d'],
  _ => const [],
};

/// Words for one of Claude Code's permission suggestions. A list of rules
/// or folders names its first and counts the rest, so the button stays
/// short: [suggestionDetail] has them all.
String suggestionLabel(Map<String, dynamic> s) {
  final items = _suggestionItems(s);
  final list = items.length > 1 ? '${items.first} 외 ${items.length - 1}개' : items.join();
  switch (s['type']) {
    case 'setMode':
      return switch (s['mode']) {
        'acceptEdits' => '허용하고 이후 편집 자동 허용',
        'bypassPermissions' => '허용하고 더 묻지 않기',
        'plan' => '허용하고 계획 모드로',
        final m => '허용하고 $m 모드로',
      };
    case 'addRules':
      return '항상 허용: $list';
    case 'addDirectories':
      return '$list 접근 허용';
  }
  return '허용하고 기억하기';
}

/// Every rule or folder a suggestion names, one a line, for its tooltip.
/// Null when its label already says it all.
String? suggestionDetail(Map<String, dynamic> s) {
  final items = _suggestionItems(s);
  if (items.length <= 1 && suggestionLabel(s).length <= 40) return null;
  return switch (s['type']) {
    'addRules' => '항상 허용:\n${items.join('\n')}',
    'addDirectories' => '접근 허용:\n${items.join('\n')}',
    _ => suggestionLabel(s),
  };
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
  /// The phone's secondary answers under 허용 / 거부: a row shorter than a
  /// full button, so they all stay in sight over the keyboard.
  static ButtonStyle get _compactSecondary => TextButton.styleFrom(
    minimumSize: Size(0, smallControlHeight),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    padding: const EdgeInsets.symmetric(horizontal: 10),
  );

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
    // A list of rules reads in full in its tooltip (a long press on a phone).
    Widget suggestion(int i, Map<String, dynamic> s) {
      final label = Text(suggestionLabel(s), maxLines: 2, overflow: TextOverflow.ellipsis);
      void onPressed() => _respond('allow', suggestion: i);
      final button = widget.compact
          ? TextButton(style: _compactSecondary, onPressed: _busy ? null : onPressed, child: label)
          : OutlinedButton(onPressed: _busy ? null : onPressed, child: label);
      final detail = suggestionDetail(s);
      return detail == null ? button : Tooltip(message: detail, waitDuration: rowTooltipWait, child: button);
    }

    final terminal = TextButton(onPressed: _busy ? null : () => _respond('terminal'), child: const Text('터미널에서 답하기'));
    final sub = permissionSubtitle(r);
    return _CardLayout(
      header: [
        _title(context, Icons.lock_outline, title, widget.ctl.info?.title),
        if (sub != null) ...[
          const SizedBox(height: 6),
          Tooltip(
            message: sub,
            waitDuration: rowTooltipWait,
            child: Text(
              sub,
              style: TextStyle(fontSize: 13, color: p.muted),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ],
      // The input gives way first: the buttons below it stay in sight.
      body: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: p.code, borderRadius: BorderRadius.circular(6)),
            child: SingleChildScrollView(
              child: ToolInputView(name: r.toolName, input: r.input ?? const {}),
            ),
          ),
        ),
      ),
      footer: [
        const SizedBox(height: 8),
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
          // Side by side where they fit, so the row of them stays short.
          Wrap(children: [for (final (i, s) in r.suggestions.indexed) suggestion(i, s), terminal]),
        ] else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            // On a touch screen (a phone on its side) 거부 stays beside 허용, in
            // the first row, which a short card always shows.
            children: [
              allow,
              if (!isDesktop) deny,
              for (final (i, s) in r.suggestions.indexed) suggestion(i, s),
              if (isDesktop) deny,
              terminal,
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
    Widget option(Question q, QuestionOption o) {
      final on = _picked[q.question]?.contains(o.label) ?? false;
      final icon = q.multiSelect
          ? (on ? Icons.check_box : Icons.check_box_outline_blank)
          : (on ? Icons.radio_button_checked : Icons.radio_button_unchecked);
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        // A label cut at three lines reads in full here (a long press on a phone).
        child: Tooltip(
          message: o.description.isEmpty ? o.label : '${o.label}\n\n${o.description}',
          waitDuration: rowTooltipWait,
          child: Material(
            color: on ? p.accentSoft : p.panel,
            shape: RoundedRectangleBorder(
              borderRadius: rowRadius,
              side: BorderSide(color: on ? p.accentLine : p.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _busy
                  ? null
                  : () => setState(() {
                      final set = _picked.putIfAbsent(q.question, () => {});
                      if (!q.multiSelect) set.clear();
                      on ? set.remove(o.label) : set.add(o.label);
                    }),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(icon, size: 16, color: on ? p.accent : p.muted),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            o.label,
                            style: const TextStyle(fontWeight: FontWeight.w500),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (o.description.isNotEmpty)
                            Text(
                              o.description,
                              style: TextStyle(fontSize: 12, color: p.muted),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return _CardLayout(
      header: [_title(context, Icons.help_outline, '${agentName(widget.ctl.server, widget.ctl.info?.agent, short: true)}의 질문', widget.ctl.info?.title)],
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, q) in qs.indexed) ...[
              const SizedBox(height: 12),
              if (q.header.isNotEmpty)
                Text(
                  q.header.toUpperCase(),
                  style: Theme.of(context).textTheme.labelSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ClampedText(q.question, maxLines: 4, style: const TextStyle(fontSize: 14)),
              const SizedBox(height: 8),
              ClampedColumn(
                id: 'question-${widget.req.requestId}-$i',
                visible: 5,
                children: [for (final o in q.options) option(q, o)],
              ),
              const SizedBox(height: 4),
              TextField(
                controller: _otherFor(q.question),
                decoration: const InputDecoration(isDense: true, hintText: '직접 답하기'),
                onChanged: (_) => setState(() {}),
              ),
            ],
          ],
        ),
      ),
      footer: [
        const SizedBox(height: 8),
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

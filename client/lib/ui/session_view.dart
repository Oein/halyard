import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'inspector.dart';
import 'permission_card.dart';
import 'terminal_screen.dart';
import 'theme.dart';
import 'timeline.dart';
import 'widgets.dart';

/// Full-screen session, for phones.
class SessionScreen extends StatelessWidget {
  const SessionScreen({super.key, required this.conn, required this.sessionId});
  final ServerConn conn;
  final String sessionId;

  @override
  Widget build(BuildContext context) => SessionView(conn: conn, sessionId: sessionId);
}

// Drafts survive switching between sessions.
final _drafts = <String, String>{};

const slashCommands = <(String, String)>[
  ('/compact', '대화를 요약해 컨텍스트를 비웁니다'),
  ('/clear', '빈 컨텍스트로 새로 시작합니다'),
  ('/context', '컨텍스트 사용량을 봅니다'),
  ('/cost', '이 세션의 사용량을 봅니다'),
  ('/model', '모델을 보거나 바꿉니다'),
  ('/init', '이 프로젝트의 CLAUDE.md를 씁니다'),
  ('/review', '현재 변경 사항을 리뷰합니다'),
  ('/memory', '메모리 파일을 편집합니다'),
  ('/status', '계정과 세션 상태를 봅니다'),
];

void openTerminal(BuildContext context, SessionController ctl) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => TerminalScreen(ctl: ctl)));

class SessionView extends StatefulWidget {
  const SessionView({
    super.key,
    required this.conn,
    required this.sessionId,
    this.embedded = false,
    this.inspectorShown = false,
    this.onToggleInspector,
    this.terminalOpen = false,
    this.onToggleTerminal,
  });
  final ServerConn conn;
  final String sessionId;

  /// Shown inside the desktop shell rather than as its own route.
  final bool embedded;
  final bool inspectorShown;
  final VoidCallback? onToggleInspector;

  /// Desktop: the terminal opens as a panel under the conversation.
  final bool terminalOpen;
  final VoidCallback? onToggleTerminal;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> {
  late final SessionController ctl = widget.conn.controller(widget.sessionId);
  late final _input = TextEditingController(text: _drafts[widget.sessionId] ?? '');
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final List<(String id, String name)> _attachments = [];
  bool _uploading = false;
  bool _sending = false;
  bool _switchingMode = false;
  double _terminalHeight = 320;

  void _terminal() {
    if (!ctl.running) return;
    if (widget.onToggleTerminal != null) {
      widget.onToggleTerminal!();
    } else {
      openTerminal(context, ctl);
    }
  }

  @override
  void initState() {
    super.initState();
    _input.addListener(() => _drafts[widget.sessionId] = _input.text);
    _focus.onKeyEvent = (node, event) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      // Enter sends on desktop; Shift+Enter makes a new line.
      if (isDesktop && event.logicalKey == LogicalKeyboardKey.enter && !HardwareKeyboard.instance.isShiftPressed) {
        // Text from the input method can still be on its way; let it land
        // before reading the field, or the last characters are lost.
        Timer(const Duration(milliseconds: 40), _send);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.escape && ctl.busy) {
        guard(context, ctl.interrupt);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 300) ctl.loadOlder();
    });
    if (isDesktop) WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send([String? text]) async {
    final t = (text ?? _input.text).trimRight();
    if ((t.isEmpty && _attachments.isEmpty) || _sending) return;
    setState(() => _sending = true);
    final ok = await guard(context, () async {
      await ctl.send(t, attachments: [for (final a in _attachments) a.$1]);
      return true;
    });
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (ok == true && text == null) {
        _input.clear();
        _attachments.clear();
      }
    });
  }

  Future<void> _attach() async {
    final files = await FilePicker.pickFiles();
    if (files.isEmpty || !mounted) return;
    setState(() => _uploading = true);
    for (final f in files) {
      final id = await guard(context, () async => ctl.upload(f.name, await f.readAsBytes()));
      if (id != null) _attachments.add((id, f.name));
    }
    if (mounted) setState(() => _uploading = false);
  }

  Future<void> _slash() async {
    final cmd = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (context) => ListView(
        shrinkWrap: true,
        children: [
          for (final (c, d) in slashCommands)
            ListTile(
              title: Text(c, style: mono(context, size: 13)),
              subtitle: Text(d),
              onTap: () => Navigator.pop(context, c),
            ),
        ],
      ),
    );
    if (cmd == null) return;
    if (_input.text.trim().isEmpty) {
      await _send(cmd);
    } else {
      _input.text = '$cmd ${_input.text}';
    }
  }

  Future<void> _setMode(String mode) async {
    if (mode == PermissionMode.bypass) {
      final ok = await confirmAction(
        context,
        title: '권한 건너뛰기를 켤까요?',
        body: 'Claude가 모든 도구를 묻지 않고 실행합니다. 이 서버의 파일을 지우거나 명령을 마음대로 실행할 수 있으니, 격리된 환경에서만 쓰세요.',
        confirm: '켜기',
        destructive: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _switchingMode = true);
    await guard(context, () => ctl.setMode(mode));
    if (mounted) setState(() => _switchingMode = false);
  }

  Future<void> _menu(String v) async {
    final info = ctl.info;
    switch (v) {
      case 'terminal':
        _terminal();
      case 'rename':
        final t = await promptText(context, title: '세션 이름 바꾸기', initial: info?.title);
        if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
      case 'stop':
        await guard(context, ctl.kill);
      case 'resume':
        await guard(context, ctl.resume);
      case 'promote':
        final name = await promptText(
          context,
          title: '프로젝트로 남기기',
          label: '프로젝트 이름',
          hint: '폴더를 서버의 프로젝트 폴더로 옮깁니다',
          confirm: '남기기',
        );
        if (name == null || name.isEmpty || !mounted) return;
        await guard(context, () async {
          if (ctl.running) await ctl.kill();
          await ctl.promote(name);
        });
      case 'archive':
        await guard(context, () => ctl.archive(!(info?.archived ?? false)));
      case 'delete':
        final ok = await confirmAction(
          context,
          title: '이 세션을 삭제할까요?',
          body: info?.scratch ?? false
              ? '임시 폴더와 그 안의 파일도 함께 삭제됩니다.'
              : info?.worktree != null
              ? 'worktree 폴더를 정리합니다. 브랜치 ${info!.branch}는 남겨 둡니다.'
              : 'remote-cl에서 사라집니다. 프로젝트에 남은 Claude Code 기록은 그대로입니다.',
          confirm: '삭제',
          destructive: true,
        );
        if (!ok || !mounted) return;
        final done = await guard(context, () async {
          await ctl.delete();
          return true;
        });
        if (done == true && mounted && !widget.embedded) Navigator.pop(context);
    }
  }

  void _allowFirst() {
    final r = ctl.pending.where((r) => r.kind == 'tool').firstOrNull;
    if (r != null) guard(context, () => ctl.respond(r, behavior: 'allow'));
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {SingleActivator(LogicalKeyboardKey.enter, meta: isMac, control: !isMac): _allowFirst},
      child: ListenableBuilder(
        listenable: Listenable.merge([ctl, widget.conn]),
        builder: (context, _) {
          final p = Palette.of(context);
          final info = ctl.info ?? widget.conn.sessions[widget.sessionId];
          if (ctl.removed) {
            return const Scaffold(
              body: EmptyState(icon: Icons.delete_outline, title: '삭제된 세션입니다'),
            );
          }
          final compact = MediaQuery.sizeOf(context).width < 600;
          final items = buildItems(ctl.events, ctl.results);
          return Scaffold(
            backgroundColor: p.bg,
            appBar: widget.embedded ? null : _phoneBar(context, info),
            body: Column(
              children: [
                if (widget.embedded) _header(context, info),
                Expanded(child: _conversation(context, items, info, compact)),
                if (widget.terminalOpen && info != null && info.running) ...[
                  MouseRegion(
                    cursor: SystemMouseCursors.resizeRow,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragUpdate: (d) => setState(
                        () => _terminalHeight = (_terminalHeight - d.delta.dy).clamp(
                          140,
                          MediaQuery.sizeOf(context).height - 260,
                        ),
                      ),
                      child: Container(height: 5, color: p.border),
                    ),
                  ),
                  SizedBox(
                    height: _terminalHeight,
                    child: TerminalPanel(
                      key: ValueKey('term-${widget.sessionId}'),
                      ctl: ctl,
                      onClose: widget.onToggleTerminal,
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _conversation(BuildContext context, List<TimelineItem> items, SessionInfo? info, bool compact) {
    return Column(
      children: [
        Expanded(child: _timeline(context, items, info, compact)),
        if (info?.state == SessionState.working) const LinearProgressIndicator(minHeight: 2),
        for (final r in ctl.pending)
          Padding(
            padding: EdgeInsets.fromLTRB(compact ? 10 : 24, 8, compact ? 10 : 24, 0),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 860, maxHeight: MediaQuery.sizeOf(context).height * 0.6),
                child: SingleChildScrollView(
                  child: PermissionCard(key: ValueKey(r.requestId), ctl: ctl, req: r, compact: compact),
                ),
              ),
            ),
          ),
        if (info != null && !info.running && !info.fresh)
          _stoppedBar(context, info)
        else
          _composer(context, info, compact),
      ],
    );
  }

  PreferredSizeWidget _phoneBar(BuildContext context, SessionInfo? info) {
    final p = Palette.of(context);
    final state = info?.state ?? SessionState.exited;
    return AppBar(
      titleSpacing: 0,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(info?.title ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
          Row(
            children: [
              StatusIcon(state, size: 10),
              const SizedBox(width: 6),
              Text(StatusIcon.label(state), style: TextStyle(fontSize: 12, color: p.stateColor(state))),
              if (info?.bypass ?? false) ...[const SizedBox(width: 8), const BypassMark(size: 11)],
              if (info?.branch != null) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    info!.branch!,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, size: 11, color: p.muted),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
      actions: [
        IconBtn(icon: Icons.terminal, tooltip: '터미널', onPressed: ctl.running ? () => openTerminal(context, ctl) : null),
        IconBtn(icon: Icons.info_outline, tooltip: '세션 정보', onPressed: () => _showInspectorSheet(context)),
        _moreMenu(info),
      ],
    );
  }

  void _showInspectorSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.7,
        child: Inspector(ctl: ctl),
      ),
    );
  }

  Widget _moreMenu(SessionInfo? info) {
    return PopupMenuButton<String>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      tooltip: '더보기',
      icon: const Icon(Icons.more_horiz, size: 18),
      onSelected: _menu,
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'rename', child: Text('이름 바꾸기')),
        if (ctl.running)
          const PopupMenuItem(value: 'stop', child: Text('Claude 멈추기'))
        else if (!ctl.fresh)
          const PopupMenuItem(value: 'resume', child: Text('재개')),
        if (info?.scratch ?? false) const PopupMenuItem(value: 'promote', child: Text('프로젝트로 남기기…')),
        PopupMenuItem(value: 'archive', child: Text(info?.archived ?? false ? '보관 해제' : '보관')),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'delete', child: Text('삭제')),
      ],
    );
  }

  Widget _header(BuildContext context, SessionInfo? info) {
    final p = Palette.of(context);
    final state = info?.state ?? SessionState.exited;
    final project = widget.conn.projectById(info?.projectId);
    final crumb = [
      project?.name ?? '임시 세션',
      ?info?.branch,
      if (info != null) info.cwd.replaceFirst(widget.conn.info?.home ?? '\u0000', '~'),
    ].join(' · ');
    return Container(
      padding: const EdgeInsets.fromLTRB(24, 12, 12, 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      // Narrow windows drop the less important bits rather than overflow.
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          return Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info?.title ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    Text(
                      crumb,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(context, color: p.muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Pill(StatusIcon.label(state), color: p.stateColor(state), icon: StatusIcon(state, size: 11)),
              if (info?.bypass ?? false) ...[
                const SizedBox(width: 6),
                if (w >= 560)
                  Pill(
                    'bypass',
                    color: p.onAccent,
                    background: p.red,
                    icon: Icon(Icons.shield, size: 11, color: p.onAccent),
                  )
                else
                  const BypassMark(),
              ],
              if (info?.modelName != null && w >= 760) ...[
                const SizedBox(width: 6),
                Pill(info!.modelName!, color: p.muted, background: p.panel2, bold: false),
              ],
              const SizedBox(width: 8),
              if (w >= 680)
                OutlinedButton.icon(
                  onPressed: ctl.running ? _terminal : null,
                  icon: const Icon(Icons.terminal, size: 15),
                  label: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [const Text('터미널'), const SizedBox(width: 6), Kbd('$modKey`')],
                  ),
                )
              else
                IconBtn(icon: Icons.terminal, tooltip: '터미널 ($modKey`)', onPressed: ctl.running ? _terminal : null),
              if (widget.onToggleInspector != null)
                IconBtn(
                  icon: widget.inspectorShown ? Icons.view_sidebar : Icons.view_sidebar_outlined,
                  tooltip: widget.inspectorShown ? '정보 패널 숨기기' : '정보 패널 보기',
                  onPressed: widget.onToggleInspector,
                ),
              _moreMenu(info),
            ],
          );
        },
      ),
    );
  }

  Widget _timeline(BuildContext context, List<TimelineItem> items, SessionInfo? info, bool compact) {
    if (ctl.loading) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty && (info?.fresh ?? false)) return _freshState(context, info!);
    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.chat_bubble_outline,
        title: info?.state == SessionState.starting ? 'Claude Code를 시작하는 중…' : 'Claude에게 말을 걸어 보세요',
        body: ctl.error,
      );
    }
    return ListView.builder(
      controller: _scroll,
      reverse: true,
      padding: EdgeInsets.fromLTRB(compact ? 12 : 24, 12, compact ? 12 : 24, 16),
      itemCount: items.length + (ctl.hasOlder ? 1 : 0),
      itemBuilder: (context, i) {
        if (i == items.length) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: ctl.loadingOlder
                  ? const CircularProgressIndicator()
                  : TextButton(onPressed: ctl.loadOlder, child: const Text('이전 메시지 불러오기')),
            ),
          );
        }
        final item = items[items.length - 1 - i];
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: SizedBox(
              width: double.infinity,
              child: TimelineTile(item, key: ValueKey(item.seq)),
            ),
          ),
        );
      },
    );
  }

  /// A session that has not started: Claude Code starts with the first
  /// message, and the worktree can still be turned on or off.
  Widget _freshState(BuildContext context, SessionInfo info) {
    final p = Palette.of(context);
    final project = widget.conn.projectById(info.projectId);
    return EmptyState(
      icon: Icons.chat_bubble_outline,
      title: 'Claude에게 말을 걸어 보세요',
      body: ctl.error ?? '첫 메시지를 보내면 ${project?.name ?? '임시 폴더'}에서 Claude Code가 시작됩니다.',
      action: project != null && project.git
          ? Container(
              padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
              decoration: BoxDecoration(
                color: p.panel,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.account_tree_outlined, size: 15, color: p.muted),
                  const SizedBox(width: 8),
                  const Text('워크트리에서 작업'),
                  const SizedBox(width: 4),
                  Tooltip(
                    message: '별도 브랜치의 작업 폴더에서 시작합니다 (claude -w)',
                    child: Icon(Icons.help_outline, size: 13, color: p.idle),
                  ),
                  const SizedBox(width: 8),
                  Transform.scale(
                    scale: 0.8,
                    child: Switch(value: info.wantWorktree, onChanged: (v) => guard(context, () => ctl.setWorktree(v))),
                  ),
                ],
              ),
            )
          : null,
    );
  }

  Widget _stoppedBar(BuildContext context, SessionInfo info) {
    final p = Palette.of(context);
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(24, 10, 24, 16),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: const BoxConstraints(maxWidth: 860),
        decoration: BoxDecoration(
          color: p.panel,
          border: Border.all(color: p.border),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            StatusIcon(SessionState.exited, size: 14),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                info.exitError?.isNotEmpty ?? false
                    ? 'Claude가 종료됐습니다: ${info.exitError}'
                    : '이 세션에서 Claude가 실행 중이 아닙니다.',
              ),
            ),
            FilledButton.icon(
              onPressed: () => guard(context, ctl.resume),
              icon: const Icon(Icons.play_arrow, size: 16),
              label: const Text('재개'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modeButton(BuildContext context, SessionInfo? info) {
    final p = Palette.of(context);
    final mode = info?.permissionMode;
    final bypass = mode == PermissionMode.bypass;
    return PopupMenuButton<String>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      tooltip: '권한 모드 (⇧Tab)',
      enabled: (ctl.running || ctl.fresh) && !_switchingMode,
      onSelected: _setMode,
      offset: const Offset(0, -8),
      position: PopupMenuPosition.over,
      constraints: const BoxConstraints(minWidth: 300, maxWidth: 340),
      itemBuilder: (context) => [
        for (final m in PermissionMode.regular)
          PopupMenuItem(
            value: m,
            child: _ModeItem(mode: m, current: mode == m),
          ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: PermissionMode.bypass,
          child: _ModeItem(mode: PermissionMode.bypass, current: bypass, danger: true),
        ),
      ],
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: bypass ? p.redSoft : null,
          border: Border.all(color: bypass ? p.red : p.border),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (bypass) ...[Icon(Icons.shield, size: 12, color: p.red), const SizedBox(width: 5)],
            if (_switchingMode)
              const SizedBox.square(dimension: 10, child: CircularProgressIndicator(strokeWidth: 1.5))
            else
              Flexible(
                child: Text(
                  PermissionMode.label(mode),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: bypass ? p.red : p.text,
                    fontWeight: bypass ? FontWeight.w600 : null,
                  ),
                ),
              ),
            const SizedBox(width: 4),
            Icon(Icons.expand_more, size: 14, color: p.muted),
          ],
        ),
      ),
    );
  }

  Widget _composer(BuildContext context, SessionInfo? info, bool compact) {
    final p = Palette.of(context);
    final busy = ctl.busy;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(compact ? 10 : 24, 10, compact ? 10 : 24, compact ? 8 : 16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              decoration: BoxDecoration(
                color: p.panel,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_attachments.isNotEmpty || _uploading)
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final a in _attachments)
                          InputChip(label: Text(a.$2), onDeleted: () => setState(() => _attachments.remove(a))),
                        if (_uploading)
                          const Padding(
                            padding: EdgeInsets.all(8),
                            child: SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                          ),
                      ],
                    ),
                  TextField(
                    controller: _input,
                    focusNode: _focus,
                    minLines: compact ? 1 : 2,
                    maxLines: 10,
                    textInputAction: TextInputAction.newline,
                    keyboardType: TextInputType.multiline,
                    decoration: InputDecoration(
                      hintText: busy ? 'Claude가 작업 중입니다 — 보낸 메시지는 대기열에 들어갑니다' : 'Claude에게 메시지 — / 로 명령',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                    ),
                  ),
                  LayoutBuilder(
                    // Narrow windows lose the hints first, then labels, so
                    // the buttons always stay on screen.
                    builder: (context, box) {
                      final w = box.maxWidth;
                      return Row(
                        children: [
                          IconBtn(icon: Icons.attach_file, tooltip: '파일 첨부', onPressed: _attach),
                          const SizedBox(width: 2),
                          if (w >= 460)
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(0, 28),
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                              ),
                              onPressed: _slash,
                              child: Text('/명령', style: mono(context, color: p.muted)),
                            )
                          else
                            IconBtn(icon: Icons.keyboard_command_key, tooltip: '슬래시 명령', onPressed: _slash),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Align(alignment: Alignment.centerLeft, child: _modeButton(context, info)),
                          ),
                          if (!compact && isDesktop && w >= 640) ...[
                            Text('⇧⏎ 줄바꿈', style: TextStyle(fontSize: 12, color: p.muted)),
                            const SizedBox(width: 8),
                          ],
                          if (busy) ...[
                            if (w >= 520)
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 30)),
                                onPressed: () => guard(context, ctl.interrupt),
                                icon: const Icon(Icons.stop, size: 14),
                                label: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text('중단'),
                                    if (!compact) ...[const SizedBox(width: 6), const Kbd('Esc')],
                                  ],
                                ),
                              )
                            else
                              IconBtn(
                                icon: Icons.stop,
                                tooltip: '중단 (Esc)',
                                onPressed: () => guard(context, ctl.interrupt),
                              ),
                            const SizedBox(width: 6),
                          ],
                          FilledButton(
                            style: FilledButton.styleFrom(minimumSize: const Size(0, 30)),
                            onPressed: _sending ? null : _send,
                            child: _sending
                                ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                                : Text(compact || w < 520 ? '보내기' : '보내기 ⏎'),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ModeItem extends StatelessWidget {
  const _ModeItem({required this.mode, required this.current, this.danger = false});
  final String mode;
  final bool current;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 20,
            child: danger
                ? Icon(Icons.shield_outlined, size: 15, color: p.red)
                : current
                ? Icon(Icons.check, size: 15, color: p.accent)
                : null,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  PermissionMode.label(mode) + (danger ? ' (bypass)' : ''),
                  style: TextStyle(fontWeight: FontWeight.w500, color: danger ? p.red : p.text),
                ),
                Text(PermissionMode.describe(mode), style: TextStyle(fontSize: 12, color: p.muted)),
              ],
            ),
          ),
          if (danger && current) Icon(Icons.check, size: 15, color: p.red),
        ],
      ),
    );
  }
}

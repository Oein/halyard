// The left column: new session, sessions waiting for an answer, the
// project tree and scratch sessions — each with its state at a glance.
import 'dart:io';

import 'package:flutter/gestures.dart';

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/models.dart';
import '../platform/reveal.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'agent_icon.dart';
import 'jobs.dart';
import 'shells.dart';
import 'files_screen.dart';
import 'history_screen.dart';
import 'theme.dart';
import 'usage.dart';
import 'widgets.dart';

class Sidebar extends StatefulWidget {
  const Sidebar({
    super.key,
    required this.conn,
    required this.selected,
    required this.onOpen,
    required this.onNewSession,
    required this.onNewScratch,
    required this.onAddProject,
  });
  final ServerConn conn;
  final String? selected;
  final void Function(String id) onOpen;
  final void Function(Project? project) onNewSession;
  final VoidCallback onNewScratch;
  final VoidCallback onAddProject;

  @override
  State<Sidebar> createState() => _SidebarState();
}

class _SidebarState extends State<Sidebar> {
  // Projects the user folded or unfolded; others follow their activity.
  // Remembered by the connection, so switching servers and back finds
  // the projects folded as they were.
  late final Map<String, bool> _open =
      widget.conn.memory.putIfAbsent('sidebar.open', () => <String, bool>{}) as Map<String, bool>;
  bool get _showArchived => widget.conn.memory['sidebar.archived'] == true;
  bool get _showScratch => widget.conn.memory['sidebar.scratch'] != false;
  set _showScratch(bool v) => widget.conn.memory['sidebar.scratch'] = v;

  /// Rows a folded list shows however few are running, before the fade.
  static const _leastShown = 3;

  /// Sessions whose Claude runs first, the stopped ones after, so a list
  /// can fold the stopped ones away.
  static List<SessionInfo> _runningFirst(List<SessionInfo> list) => [
    ...list.where((s) => s.running),
    ...list.where((s) => !s.running),
  ];

  /// A project's sessions under its row: those running and its shells,
  /// then the stopped ones fading into "N개 더 보기".
  Widget _projectSessions(Project pr) {
    final p = Palette.of(context);
    final conn = widget.conn;
    final sessions = conn.sessionsOf(pr.id);
    final shells = conn.shellsOf(pr.id);
    if (sessions.isEmpty && shells.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(10, 2, 6, 6),
        child: Text('세션 없음', style: TextStyle(fontSize: 12, color: p.muted)),
      );
    }
    final running = sessions.where((s) => s.running).toList();
    return ClampedColumn(
      id: 'sidebar.project.${pr.id}',
      visible: math.max(running.length + shells.length, _leastShown),
      children: [
        for (final s in running) _row(s),
        for (final sh in shells) ShellRow(conn: conn, shell: sh, title: pr.name),
        for (final s in sessions.where((s) => !s.running)) _row(s),
      ],
    );
  }

  set _showArchived(bool v) => widget.conn.memory['sidebar.archived'] = v;

  // Sessions picked for a bulk action: ⌘/Ctrl-click toggles, Shift-click
  // and dragging across rows pick a range, a long press starts on phones.
  final Set<String> _picked = {};
  String? _anchor;
  String? _dragFrom;

  /// Session rows top to bottom, as last built; ranges follow it.
  List<String> _order = [];

  static bool get _toggleKey =>
      Platform.isMacOS ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;

  void _pickRange(String from, String to) {
    final a = _order.indexOf(from), b = _order.indexOf(to);
    if (a < 0 || b < 0) return;
    _picked
      ..clear()
      ..addAll(_order.sublist(a < b ? a : b, (a < b ? b : a) + 1));
  }

  void _tap(String id) {
    if (HardwareKeyboard.instance.isShiftPressed) {
      setState(() => _pickRange(_anchor ?? widget.selected ?? id, id));
    } else if (_toggleKey || (!isDesktop && _picked.isNotEmpty)) {
      setState(() {
        if (_picked.isEmpty && widget.selected != null && isDesktop) _picked.add(widget.selected!);
        if (!_picked.remove(id)) _picked.add(id);
        _anchor = id;
      });
    } else {
      setState(() {
        _picked.clear();
        _anchor = id;
      });
      widget.onOpen(id);
    }
  }

  Widget _row(SessionInfo s) => Listener(
    onPointerDown: (e) {
      if (e.kind == PointerDeviceKind.mouse && e.buttons == kPrimaryMouseButton && !_toggleKey) _dragFrom = s.id;
    },
    child: MouseRegion(
      onEnter: (e) {
        if (_dragFrom != null && e.buttons == kPrimaryMouseButton) {
          setState(() {
            _pickRange(_dragFrom!, s.id);
            _anchor = _dragFrom;
          });
        }
      },
      child: SessionRow(
        s: s,
        selected: s.id == widget.selected,
        picked: _picked.contains(s.id),
        onTap: () => _tap(s.id),
        onLongPress: isDesktop ? null : () => setState(() => _picked.add(s.id)),
        onMenu: (at) => _picked.length > 1 && _picked.contains(s.id) ? _bulkMenu(at) : _sessionMenu(s, at),
      ),
    ),
  );

  List<SessionInfo> get _pickedSessions => [
    for (final id in _order)
      if (_picked.contains(id) && widget.conn.sessions[id] != null) widget.conn.sessions[id]!,
  ];

  Future<void> _bulkMenu(Offset at) async {
    final v = await showAppMenu<String>(context, at: at, [
      if (_pickedSessions.any((s) => s.running)) menuItem('stop', 'Claude 멈추기'),
      menuItem('archive', '보관'),
      const PopupMenuDivider(),
      menuItem('delete', '삭제…', color: Palette.of(context).red),
    ]);
    if (v != null) await _bulk(v);
  }

  Future<void> _bulk(String action) async {
    final list = _pickedSessions;
    if (list.isEmpty) return;
    if (action == 'delete') {
      final ok = await confirmAction(
        context,
        title: '세션 ${list.length}개를 삭제할까요?',
        body: list.any((s) => s.scratch) ? '임시 세션은 임시 폴더와 그 안의 파일도 함께 삭제됩니다.' : 'Halyard 목록에서 지웁니다.',
        confirm: '삭제',
        destructive: true,
      );
      if (!ok) return;
    }
    if (!mounted) return;
    await guard(context, () async {
      for (final s in list) {
        final ctl = widget.conn.controller(s.id);
        switch (action) {
          case 'stop':
            if (s.running) await ctl.kill();
          case 'archive':
            if (!s.archived) await ctl.archive(true);
          case 'delete':
            await ctl.delete();
        }
      }
    });
    if (mounted) setState(_picked.clear);
  }

  Future<void> _sessionMenu(SessionInfo s, Offset at) async {
    final ctl = widget.conn.controller(s.id);
    final v = await showAppMenu<String>(context, at: at, [
      menuItem('open', '열기'),
      menuItem('rename', '이름 바꾸기…'),
      if (s.running)
        menuItem('stop', '${agentName(widget.conn, s.agent, short: true)} 멈추기')
      else if (!s.fresh)
        menuItem('resume', '재개'),
      menuItem('archive', s.archived ? '보관 해제' : '보관'),
      const PopupMenuDivider(),
      if (s.cwd.isNotEmpty && widget.conn.profile.local && fileManagerName != null)
        menuItem('reveal', '$fileManagerName에서 열기'),
      if (s.cwd.isNotEmpty) menuItem('copyPath', '경로 복사'),
      const PopupMenuDivider(),
      menuItem('delete', '삭제…', color: Palette.of(context).red),
    ]);
    if (!mounted || v == null) return;
    switch (v) {
      case 'reveal':
        await openInFileManager(context, s.cwd);
      case 'copyPath':
        await copyPath(context, s.cwd);
      case 'open':
        widget.onOpen(s.id);
      case 'rename':
        final t = await promptText(context, title: '세션 이름 바꾸기', initial: s.title);
        if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
      case 'stop':
        await guard(context, ctl.kill);
      case 'resume':
        await guard(context, ctl.resume);
      case 'archive':
        await guard(context, () => ctl.archive(!s.archived));
      case 'delete':
        final ok = await confirmAction(
          context,
          title: '이 세션을 삭제할까요?',
          body: s.scratch ? '임시 폴더와 그 안의 파일도 함께 삭제됩니다.' : 'Halyard 목록에서 지웁니다.',
          confirm: '삭제',
          destructive: true,
        );
        if (ok && mounted) await guard(context, ctl.delete);
    }
  }

  Widget _bulkBar(BuildContext context) {
    final p = Palette.of(context);
    final running = _pickedSessions.any((s) => s.running);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => setState(_picked.clear)},
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
        decoration: BoxDecoration(
          color: p.panel2,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text('${_picked.length}개 선택됨', style: const TextStyle(fontWeight: FontWeight.w500)),
            ),
            if (running)
              IconBtn(icon: Icons.stop_circle_outlined, tooltip: 'Claude 멈추기', onPressed: () => _bulk('stop')),
            IconBtn(icon: Icons.archive_outlined, tooltip: '보관', onPressed: () => _bulk('archive')),
            IconBtn(icon: Icons.delete_outline, tooltip: '삭제…', color: p.red, onPressed: () => _bulk('delete')),
            IconBtn(icon: Icons.close, tooltip: '선택 해제', onPressed: () => setState(_picked.clear)),
          ],
        ),
      ),
    );
  }

  bool _isOpen(Project p, List<SessionInfo> sessions) =>
      _open[p.id] ?? (sessions.any((s) => s.running) || sessions.any((s) => s.id == widget.selected));

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final conn = widget.conn;
    final waiting = conn.waitingSessions;
    final scratch = conn.sessionsOf(null);
    final archived = conn.archivedSessions;
    final jobs = conn.recentJobs;
    final app = AppScope.of(context);
    final projects = conn.projectsByActivity;
    _order = [
      for (final pr in projects)
        if (_isOpen(pr, conn.sessionsOf(pr.id))) ..._runningFirst(conn.sessionsOf(pr.id)).map((s) => s.id),
      if (_showScratch) ..._runningFirst(scratch).map((s) => s.id),
    ];
    _picked.removeWhere((id) => !_order.contains(id));
    // A Material, not a coloured Container: the rows' hover ink paints on
    // it, where a Container's colour would cover it.
    return Material(
      color: p.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 10, 8, 6),
            child: FilledButton(
              onPressed: conn.connected ? () => widget.onNewSession(null) : null,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.add, size: 16),
                  const SizedBox(width: 6),
                  const Text('새 세션'),
                  if (isDesktop) ...[const SizedBox(width: 8), Kbd('${modKey}N', color: p.onAccent)],
                ],
              ),
            ),
          ),
          Expanded(
            child: Listener(
              onPointerUp: (_) => _dragFrom = null,
              onPointerCancel: (_) => _dragFrom = null,
              child: RefreshIndicator(
                onRefresh: () => guard(context, conn.refresh),
                // Slivers: each project's row stays at the top while its
                // sessions scroll under it, until the next project's pushes
                // it away.
                child: CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                      sliver: SliverList.list(
                        children: [
                          if (waiting.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                              child: SectionLabel('응답 필요 · ${waiting.length}', color: p.amber),
                            ),
                            for (final s in waiting) _NeedsYou(conn: conn, s: s, onTap: () => widget.onOpen(s.id)),
                            const SizedBox(height: 8),
                          ],
                          if (jobs.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                              child: Tooltip(
                                message: 'claude --bg, /background로 띄운 세션입니다. 누르면 터미널로 엽니다.',
                                child: SectionLabel('백그라운드 에이전트 · ${jobs.length}'),
                              ),
                            ),
                            for (final j in jobs)
                              JobRow(
                                job: j,
                                onTap: () => showJobTerminal(context, conn, j),
                                onRemove: () => removeJob(context, conn, j),
                              ),
                            const SizedBox(height: 8),
                          ],
                          Padding(
                            padding: const EdgeInsets.fromLTRB(6, 4, 0, 2),
                            child: SectionLabel(
                              '프로젝트',
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (projects.isNotEmpty)
                                    Builder(
                                      builder: (context) {
                                        final anyOpen = projects.any((pr) => _isOpen(pr, conn.sessionsOf(pr.id)));
                                        return IconBtn(
                                          icon: anyOpen ? Icons.unfold_less : Icons.unfold_more,
                                          tooltip: anyOpen ? '프로젝트 모두 접기' : '프로젝트 모두 펼치기',
                                          size: 14,
                                          onPressed: () => setState(() {
                                            for (final pr in projects) {
                                              _open[pr.id] = !anyOpen;
                                            }
                                          }),
                                        );
                                      },
                                    ),
                                  IconBtn(
                                    icon: Icons.add,
                                    tooltip: '프로젝트 추가',
                                    size: 14,
                                    onPressed: conn.connected ? widget.onAddProject : null,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (conn.projects.isEmpty && conn.connected)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                              child: Text(
                                '서버의 폴더를 추가하거나 GitHub 저장소를 clone하세요.',
                                style: TextStyle(fontSize: 12, color: p.muted),
                              ),
                            ),
                        ],
                      ),
                    ),
                    for (final pr in projects)
                      SliverMainAxisGroup(
                        slivers: [
                          SliverPersistentHeader(
                            pinned: true,
                            delegate: _PinnedRow(
                              height: groupRowHeight,
                              color: p.panel,
                              child: _ProjectRow(
                                conn: conn,
                                project: pr,
                                open: _isOpen(pr, conn.sessionsOf(pr.id)),
                                onToggle: (v) => setState(() => _open[pr.id] = v),
                                onNew: () => widget.onNewSession(pr),
                                onOpenSession: widget.onOpen,
                              ),
                            ),
                          ),
                          if (_isOpen(pr, conn.sessionsOf(pr.id)))
                            SliverPadding(
                              padding: const EdgeInsets.fromLTRB(20, 0, 8, 0),
                              sliver: SliverToBoxAdapter(child: _projectSessions(pr)),
                            ),
                        ],
                      ),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(8, 10, 8, 12),
                      sliver: SliverList.list(
                        children: [
                          FoldHeader(
                            title: '임시 세션',
                            open: _showScratch,
                            onToggle: () => setState(() => _showScratch = !_showScratch),
                            trailing: IconBtn(
                              icon: Icons.add,
                              tooltip: '새 임시 세션',
                              size: 14,
                              onPressed: conn.connected ? widget.onNewScratch : null,
                            ),
                          ),
                          if (_showScratch) ...[
                            if (scratch.isEmpty)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                child: Text(
                                  '프로젝트 없이 임시 폴더에서 바로 시작합니다.',
                                  style: TextStyle(fontSize: 12, color: p.muted),
                                ),
                              ),
                            ClampedColumn(
                              id: 'sidebar.scratch',
                              visible: math.max(scratch.where((s) => s.running).length, _leastShown),
                              children: [for (final s in _runningFirst(scratch)) _row(s)],
                            ),
                          ],
                          if (archived.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            FoldHeader(
                              title: '보관함 · ${archived.length}',
                              open: _showArchived,
                              onToggle: () => setState(() => _showArchived = !_showArchived),
                            ),
                            if (_showArchived)
                              // Eight, then the rest fading into "더 보기".
                              ClampedColumn(
                                id: 'sidebar.archived',
                                visible: 8,
                                children: [
                                  for (final s in archived)
                                    SessionRow(
                                      s: s,
                                      selected: s.id == widget.selected,
                                      onTap: () => widget.onOpen(s.id),
                                      onMenu: (at) => _sessionMenu(s, at),
                                      subtitle: s.scratch ? '임시' : conn.projectById(s.projectId)?.name,
                                      action: IconBtn(
                                        icon: Icons.unarchive_outlined,
                                        tooltip: '보관 해제',
                                        size: 14,
                                        onPressed: () => guard(context, () => conn.controller(s.id).archive(false)),
                                      ),
                                    ),
                                ],
                              ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_picked.length > 1 || (!isDesktop && _picked.isNotEmpty)) _bulkBar(context),
          UsageFooter(
            conn: conn,
            agent: widget.selected == null ? null : (conn.sessions[widget.selected]?.agent ?? 'claude'),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                Icon(Icons.laptop_mac, size: 14, color: p.muted),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    app.deviceName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NeedsYou extends StatelessWidget {
  const _NeedsYou({required this.conn, required this.s, required this.onTap});
  final ServerConn conn;
  final SessionInfo s;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final req = s.pending.firstOrNull;
    final what = switch (req?.kind) {
      'question' => '질문에 답해 주세요',
      'trust' => '폴더 신뢰 확인',
      _ => '${req?.toolName ?? '도구'} 허용 요청',
    };
    final project = conn.projectById(s.projectId)?.name ?? '임시';
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: Color.alphaBlend(p.amberSoft, p.panel),
        shape: RoundedRectangleBorder(
          borderRadius: rowRadius,
          side: BorderSide(color: p.amberLine),
        ),
        child: InkWell(
          borderRadius: rowRadius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                const StatusIcon(SessionState.waiting),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                      Text(
                        '$project · $what',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.muted),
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
  }
}

/// A session in the tree: state icon, title, and its state or age.
class SessionRow extends StatelessWidget {
  const SessionRow({
    super.key,
    required this.s,
    required this.selected,
    required this.onTap,
    this.picked = false,
    this.onLongPress,
    this.onMenu,
    this.subtitle,
    this.action,
  });
  final SessionInfo s;
  final bool selected;
  final VoidCallback onTap;

  /// Part of a multi-selection.
  final bool picked;
  final VoidCallback? onLongPress;

  /// Right-click: a context menu at that point.
  final void Function(Offset at)? onMenu;

  /// Where the session lives, shown after the title (archived sessions).
  final String? subtitle;

  /// A button at the end of the row.
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final stopped = s.state == SessionState.exited;
    final trailing = switch (s.state) {
      SessionState.waiting => Pill('응답 필요', color: p.amber),
      SessionState.working || SessionState.starting => Text(
        StatusIcon.label(s.state),
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: p.accent),
      ),
      SessionState.idle when s.agentsOnly => Text(
        '에이전트 ${s.runningAgents + s.runningWorkflows}',
        style: TextStyle(fontSize: 11, color: p.accent),
      ),
      _ => Text(relativeTime(s.lastActiveAt), style: TextStyle(fontSize: 11, color: p.muted)),
    };
    // On hover, a moment later: the whole title and what the session is
    // doing, for rows too narrow to show them.
    return HoverTile(
      chevron: false,
      selected: selected,
      fill: picked ? p.accentSoft : null,
      height: rowHeight,
      padding: const EdgeInsets.symmetric(horizontal: rowInset),
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapUp: onMenu == null ? null : (d) => onMenu!(d.globalPosition),
      tooltip: [
        s.displayTitle,
        [
          StatusIcon.label(s.state, agents: s.agentsOnly),
          if (!s.claude) s.agent!,
          '마지막 활동 ${relativeTime(s.lastActiveAt)}',
        ].join(' · '),
      ].join('\n'),
      child: Row(
        children: [
          StatusIcon(s.state, agents: s.agentsOnly),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              s.displayTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: stopped ? p.muted : p.text),
            ),
          ),
          const SizedBox(width: 6),
          if (subtitle != null) ...[
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 90),
              child: Text(
                subtitle!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: p.muted),
              ),
            ),
            const SizedBox(width: 6),
          ],
          if (s.bypass) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
          AgentIcon(s.agent ?? 'claude', size: 13),
          const SizedBox(width: 4),
          if (s.worktree != null) ...[
            Tooltip(
              message: s.branch ?? '',
              child: Icon(Icons.call_split, size: 12, color: p.muted),
            ),
            const SizedBox(width: 4),
          ],
          trailing,
          if (action != null) ...[const SizedBox(width: 2), action!],
        ],
      ),
    );
  }
}

class _ProjectRow extends StatelessWidget {
  const _ProjectRow({
    required this.conn,
    required this.project,
    required this.open,
    required this.onToggle,
    required this.onNew,
    required this.onOpenSession,
  });
  final ServerConn conn;
  final Project project;
  final bool open;
  final ValueChanged<bool> onToggle;
  final VoidCallback onNew;
  final void Function(String) onOpenSession;

  Future<void> _menu(BuildContext context, String v) async {
    switch (v) {
      case 'reveal':
        await openInFileManager(context, project.path);
      case 'copyPath':
        await copyPath(context, project.path);
      case 'shell':
        await openProjectShell(context, conn, project);
      case 'files':
        await showPanel<void>(
          context,
          FilesScreen(conn: conn, root: project.path, title: project.name),
          width: 760,
          height: 640,
        );
      case 'history':
        final id = await showPanel<String>(
          context,
          HistoryScreen(conn: conn, project: project),
          width: 680,
          height: 600,
        );
        if (id != null) onOpenSession(id);
      case 'worktree':
        await guard(context, () => conn.updateProject(project.id, alwaysWorktree: !project.alwaysWorktree));
      case 'rename':
        final name = await promptText(context, title: '프로젝트 이름 바꾸기', initial: project.name);
        if (name != null && name.isNotEmpty && context.mounted) {
          await guard(context, () => conn.updateProject(project.id, name: name));
        }
      case 'remove':
        final ok = await confirmAction(
          context,
          title: '${project.name}를 목록에서 뺄까요?',
          body:
              '실행 중인 세션은 멈추고, Halyard에서 프로젝트와 세션 목록만 사라집니다. '
              '서버의 폴더와 Claude Code 기록은 그대로 남습니다.',
          confirm: '빼기',
          destructive: true,
        );
        if (ok && context.mounted) await guard(context, () => conn.call('project.remove', {'id': project.id}));
    }
  }

  /// The project's menu, the same from a right-click (at [at]) and from
  /// its "⋯" button (below it).
  Future<void> _showMenu(BuildContext context, Offset? at) async {
    final v = await showAppMenu<String>(context, at: at, [
      menuItem('new', '새 세션…', checked: false),
      menuItem('files', '파일 보기…', checked: false),
      menuItem('shell', '터미널 열기', checked: false),
      if (conn.profile.local && fileManagerName != null) menuItem('reveal', '$fileManagerName에서 열기', checked: false),
      menuItem('copyPath', '경로 복사', checked: false),
      menuItem('history', '지난 Claude Code 세션…', checked: false),
      if (project.git) menuItem('worktree', '새 세션은 항상 workspace로', checked: project.alwaysWorktree),
      menuItem('rename', '이름 바꾸기…', checked: false),
      const PopupMenuDivider(),
      menuItem('remove', '목록에서 빼기', checked: false),
    ]);
    if (v == 'new') {
      onNew();
    } else if (v != null && context.mounted) {
      await _menu(context, v);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final sessions = conn.sessionsOf(project.id);
    final waiting = sessions.where((s) => s.state == SessionState.waiting).length;
    final working = sessions.where((s) => s.state == SessionState.working || s.state == SessionState.starting).length;
    return HoverTile(
      chevron: false,
      height: groupRowHeight,
      padding: const EdgeInsets.only(left: rowInset),
      onTap: () => onToggle(!open),
      onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
      child: Row(
        children: [
          FoldChevron(open: open),
          const SizedBox(width: 4),
          Expanded(
            child: Tooltip(
              message: project.path,
              waitDuration: rowTooltipWait,
              child: Text(
                project.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w500),
              ),
            ),
          ),
          const SizedBox(width: 6),
          // The total stays; what is waiting or working comes beside it.
          if (sessions.isNotEmpty) ...[
            Pill('${sessions.length}', color: p.muted, bold: false),
            const SizedBox(width: 4),
          ],
          if (waiting > 0) ...[
            Pill(
              '$waiting',
              color: p.amber,
              icon: Text(
                '!',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: p.amber),
              ),
            ),
            const SizedBox(width: 4),
          ],
          if (working > 0) ...[
            Pill('$working', color: p.accent, icon: const StatusIcon(SessionState.working, size: 9)),
            const SizedBox(width: 4),
          ],
          IconBtn(
            icon: Icons.add_comment_outlined,
            tooltip: '이 프로젝트에 새 세션',
            size: 14,
            onPressed: conn.connected ? onNew : null,
          ),
          Builder(
            builder: (bc) =>
                IconBtn(icon: Icons.more_horiz, size: 14, tooltip: '프로젝트 메뉴', onPressed: () => _showMenu(bc, null)),
          ),
        ],
      ),
    );
  }
}

extension on SessionInfo {
  /// The title, or 제목 없음 for a session that has none yet.
  String get displayTitle => title.isEmpty ? '제목 없음' : title;
}

/// A row that stays at the top of the list while what it heads scrolls by.
class _PinnedRow extends SliverPersistentHeaderDelegate {
  _PinnedRow({required this.height, required this.color, required this.child});
  final double height;
  final Color color;
  final Widget child;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => ColoredBox(
    color: color,
    child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: child),
  );

  @override
  bool shouldRebuild(_PinnedRow old) => true;
}

/// Opens [path], a folder of the local server's, in the file manager.
Future<void> openInFileManager(BuildContext context, String path) async {
  final ok = await revealFolder(path);
  if (!ok && context.mounted) showToast(context, '폴더를 찾을 수 없습니다: $path');
}

/// Copies [path] and says so.
Future<void> copyPath(BuildContext context, String path) async {
  await Clipboard.setData(ClipboardData(text: path));
  if (context.mounted) showToast(context, '경로를 복사했습니다');
}

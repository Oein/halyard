// The left column: new session, sessions waiting for an answer, the
// project tree and scratch sessions — each with its state at a glance.
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'history_screen.dart';
import 'theme.dart';
import 'widgets.dart';

class Sidebar extends StatefulWidget {
  const Sidebar({
    super.key,
    required this.conn,
    required this.selected,
    required this.onOpen,
    required this.onNewSession,
    required this.onAddProject,
  });
  final ServerConn conn;
  final String? selected;
  final void Function(String id) onOpen;
  final void Function(Project? project) onNewSession;
  final VoidCallback onAddProject;

  @override
  State<Sidebar> createState() => _SidebarState();
}

class _SidebarState extends State<Sidebar> {
  // Projects the user folded or unfolded; others follow their activity.
  final Map<String, bool> _open = {};

  Future<void> _sessionMenu(SessionInfo s, Offset at) async {
    final ctl = widget.conn.controller(s.id);
    final v = await showMenu<String>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        const PopupMenuItem(value: 'open', height: 32, child: Text('열기')),
        const PopupMenuItem(value: 'rename', height: 32, child: Text('이름 바꾸기…')),
        if (s.running)
          const PopupMenuItem(value: 'stop', height: 32, child: Text('Claude 멈추기'))
        else if (!s.fresh)
          const PopupMenuItem(value: 'resume', height: 32, child: Text('재개')),
        PopupMenuItem(value: 'archive', height: 32, child: Text(s.archived ? '보관 해제' : '보관')),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'delete',
          height: 32,
          child: Text('삭제…', style: TextStyle(color: Palette.of(context).red)),
        ),
      ],
    );
    if (!mounted || v == null) return;
    switch (v) {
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
          body: s.scratch ? '임시 폴더와 그 안의 파일도 함께 삭제됩니다.' : 'remote-cl 목록에서 지웁니다.',
          confirm: '삭제',
          destructive: true,
        );
        if (ok && mounted) await guard(context, ctl.delete);
    }
  }

  bool _isOpen(Project p, List<SessionInfo> sessions) =>
      _open[p.id] ?? (sessions.any((s) => s.running) || sessions.any((s) => s.id == widget.selected));

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final conn = widget.conn;
    final waiting = conn.waitingSessions;
    final scratch = conn.sessionsOf(null);
    final app = AppScope.of(context);
    return Container(
      color: p.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 10, 8, 6),
            child: FilledButton(
              onPressed: conn.connected ? () => widget.onNewSession(null) : null,
              style: FilledButton.styleFrom(minimumSize: const Size(0, 32)),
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
            child: RefreshIndicator(
              onRefresh: () => guard(context, conn.refresh),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                children: [
                  if (waiting.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                      child: SectionLabel('응답 필요 · ${waiting.length}', color: p.amber),
                    ),
                    for (final s in waiting) _NeedsYou(conn: conn, s: s, onTap: () => widget.onOpen(s.id)),
                    const SizedBox(height: 8),
                  ],
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 4, 0, 2),
                    child: SectionLabel(
                      '프로젝트',
                      trailing: IconBtn(
                        icon: Icons.add,
                        tooltip: '프로젝트 추가',
                        size: 15,
                        onPressed: conn.connected ? widget.onAddProject : null,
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
                  for (final pr in conn.projects) ...[
                    _ProjectRow(
                      conn: conn,
                      project: pr,
                      open: _isOpen(pr, conn.sessionsOf(pr.id)),
                      onToggle: (v) => setState(() => _open[pr.id] = v),
                      onNew: () => widget.onNewSession(pr),
                      onOpenSession: widget.onOpen,
                    ),
                    if (_isOpen(pr, conn.sessionsOf(pr.id)))
                      Padding(
                        padding: const EdgeInsets.only(left: 12),
                        child: Column(
                          children: [
                            if (conn.sessionsOf(pr.id).isEmpty)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(10, 2, 6, 6),
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: Text('세션 없음', style: TextStyle(fontSize: 12, color: p.muted)),
                                ),
                              ),
                            for (final s in conn.sessionsOf(pr.id))
                              SessionRow(
                                s: s,
                                selected: s.id == widget.selected,
                                onTap: () => widget.onOpen(s.id),
                                onMenu: (at) => _sessionMenu(s, at),
                              ),
                          ],
                        ),
                      ),
                  ],
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 4, 0, 2),
                    child: SectionLabel(
                      '임시 세션',
                      trailing: IconBtn(
                        icon: Icons.add,
                        tooltip: '새 임시 세션',
                        size: 15,
                        onPressed: conn.connected ? () => widget.onNewSession(null) : null,
                      ),
                    ),
                  ),
                  if (scratch.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                      child: Text('프로젝트 없이 임시 폴더에서 바로 시작합니다.', style: TextStyle(fontSize: 12, color: p.muted)),
                    ),
                  for (final s in scratch)
                    SessionRow(
                      s: s,
                      selected: s.id == widget.selected,
                      onTap: () => widget.onOpen(s.id),
                      onMenu: (at) => _sessionMenu(s, at),
                    ),
                ],
              ),
            ),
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
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: p.amberLine),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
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
                        s.title,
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
  const SessionRow({super.key, required this.s, required this.selected, required this.onTap, this.onMenu});
  final SessionInfo s;
  final bool selected;
  final VoidCallback onTap;

  /// Right-click: a context menu at that point.
  final void Function(Offset at)? onMenu;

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
      _ => Text(relativeTime(s.lastActiveAt), style: TextStyle(fontSize: 11, color: p.muted)),
    };
    return Material(
      color: selected ? p.select : Colors.transparent,
      borderRadius: BorderRadius.circular(5),
      child: InkWell(
        borderRadius: BorderRadius.circular(5),
        hoverColor: p.hover,
        onTap: onTap,
        onSecondaryTapUp: onMenu == null ? null : (d) => onMenu!(d.globalPosition),
        child: SizedBox(
          height: 26,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                StatusIcon(s.state),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    s.title.isEmpty ? '제목 없음' : s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: stopped ? p.muted : p.text),
                  ),
                ),
                if (s.bypass) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
                if (s.worktree != null) ...[
                  Tooltip(
                    message: s.branch ?? '',
                    child: Icon(Icons.call_split, size: 12, color: p.muted),
                  ),
                  const SizedBox(width: 4),
                ],
                trailing,
              ],
            ),
          ),
        ),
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
          body: 'remote-cl에서 프로젝트와 세션 목록만 사라집니다. 서버의 폴더와 Claude Code 기록은 그대로 남습니다.',
          confirm: '빼기',
          destructive: true,
        );
        if (ok && context.mounted) await guard(context, () => conn.call('project.remove', {'id': project.id}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final sessions = conn.sessionsOf(project.id);
    final waiting = sessions.where((s) => s.state == SessionState.waiting).length;
    final working = sessions.where((s) => s.state == SessionState.working || s.state == SessionState.starting).length;
    return InkWell(
      borderRadius: BorderRadius.circular(5),
      hoverColor: p.hover,
      onTap: () => onToggle(!open),
      onSecondaryTapUp: (d) async {
        final at = d.globalPosition;
        final v = await showMenu<String>(
          popUpAnimationStyle: AnimationStyle.noAnimation,
          context: context,
          position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
          items: [
            const PopupMenuItem(value: 'new', height: 32, child: Text('새 세션…')),
            const PopupMenuItem(value: 'history', height: 32, child: Text('지난 Claude Code 세션…')),
            if (project.git)
              CheckedPopupMenuItem(
                value: 'worktree',
                checked: project.alwaysWorktree,
                child: const Text('새 세션은 항상 workspace로'),
              ),
            const PopupMenuItem(value: 'rename', height: 32, child: Text('이름 바꾸기…')),
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'remove', height: 32, child: Text('목록에서 빼기')),
          ],
        );
        if (v == 'new') {
          onNew();
        } else if (v != null && context.mounted) {
          await _menu(context, v);
        }
      },
      child: SizedBox(
        height: 28,
        child: Padding(
          padding: const EdgeInsets.only(left: 4),
          child: Row(
            children: [
              AnimatedRotation(
                turns: open ? 0.25 : 0,
                duration: const Duration(milliseconds: 120),
                child: Icon(Icons.chevron_right, size: 15, color: p.muted),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Tooltip(
                  message: project.path,
                  waitDuration: const Duration(milliseconds: 800),
                  child: Text(
                    project.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
              ),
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
              if (waiting + working == 0 && sessions.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text('${sessions.length}', style: TextStyle(fontSize: 11, color: p.muted)),
                ),
              IconBtn(
                icon: Icons.add_comment_outlined,
                tooltip: '이 프로젝트에 새 세션',
                size: 14,
                onPressed: conn.connected ? onNew : null,
              ),
              SizedBox(
                width: 26,
                child: PopupMenuButton<String>(
                  popUpAnimationStyle: AnimationStyle.noAnimation,
                  tooltip: '프로젝트 메뉴',
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_horiz, size: 15, color: p.muted),
                  onSelected: (v) => _menu(context, v),
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'history', child: Text('지난 Claude Code 세션…')),
                    if (project.git)
                      CheckedPopupMenuItem(
                        value: 'worktree',
                        checked: project.alwaysWorktree,
                        child: const Text('새 세션은 항상 workspace로'),
                      ),
                    const PopupMenuItem(value: 'rename', child: Text('이름 바꾸기')),
                    const PopupMenuDivider(),
                    const PopupMenuItem(value: 'remove', child: Text('목록에서 빼기')),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

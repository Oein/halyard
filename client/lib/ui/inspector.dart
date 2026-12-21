// The session inspector: context use, Claude's plan, files it changed,
// and the session's settings, beside the conversation.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'agent_icon.dart';
import 'agents.dart';
import 'goal.dart';
import 'ports_screen.dart';
import 'tasks.dart';
import 'theme.dart';
import 'timeline.dart';
import 'widgets.dart';
import 'workflows.dart';

class FileChange {
  FileChange(this.path);
  final String path;
  int added = 0;
  int removed = 0;
}

/// Files touched by Edit, MultiEdit and Write, most recent last.
List<FileChange> fileChanges(List<TimelineEvent> events, Map<String, TimelineEvent> results) {
  final byPath = <String, FileChange>{};
  for (final e in events) {
    if (e.kind != EventKind.toolUse) continue;
    final counts = toolLineCounts(e.toolName, e.input);
    final path = e.input?['file_path'] as String?;
    if (counts == null || path == null) continue;
    final r = e.toolUseId == null ? null : results[e.toolUseId];
    if (r == null || r.isError) continue; // not applied
    final c = byPath.remove(path) ?? FileChange(path);
    c.added += counts.$1;
    c.removed += counts.$2;
    byPath[path] = c;
  }
  return byPath.values.toList();
}

/// The newest TodoWrite list.
List<Map> latestTodos(List<TimelineEvent> events) {
  for (final e in events.reversed) {
    if (e.kind == EventKind.toolUse && e.toolName == 'TodoWrite') {
      return [
        for (final t in (e.input?['todos'] as List? ?? const []))
          if (t is Map) t,
      ];
    }
  }
  return const [];
}

class Inspector extends StatefulWidget {
  const Inspector({super.key, required this.ctl, this.onTerminal, this.projectPath});
  final SessionController ctl;
  final VoidCallback? onTerminal;
  final String? projectPath;

  @override
  State<Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<Inspector> {
  // What is worked out from the events, kept until they change: the info
  // updates that come every 200 ms while a reply streams leave them alone.
  SessionController? _of;
  int _revision = -1;
  List<Map> _todos = const [];
  Goal? _goal;
  List<FileChange> _files = const [];

  // The changed files' rows, kept with what they were built from.
  Object? _rowsFrom;
  List<Widget> _fileRows = const [];

  void _derive() {
    final ctl = widget.ctl;
    if (identical(ctl, _of) && ctl.revision == _revision) return;
    _of = ctl;
    _revision = ctl.revision;
    _todos = latestTodos(ctl.events);
    _goal = Goal.latest(ctl.goalEvents);
    _files = fileChanges(ctl.events, ctl.results);
  }

  List<Widget> _rows(BuildContext context, String? base) {
    final p = Palette.of(context);
    final from = (_files, base, p);
    if (from == _rowsFrom) return _fileRows;
    _rowsFrom = from;
    return _fileRows = [
      for (final f in _files.reversed)
        Tooltip(
          message: f.path,
          waitDuration: rowTooltipWait,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: rowInset, vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _relative(f.path, base),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context),
                  ),
                ),
                if (f.added > 0) Text(' +${f.added}', style: mono(context, color: p.green)),
                if (f.removed > 0) Text(' −${f.removed}', style: mono(context, color: p.red)),
              ],
            ),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final ctl = widget.ctl;
    final onTerminal = widget.onTerminal;
    final projectPath = widget.projectPath;
    return ListenableBuilder(
      listenable: ctl,
      builder: (context, _) {
        _derive();
        final info = ctl.info;
        final todos = _todos;
        final goal = _goal;
        final files = _files;
        final pct = info?.contextPercent;
        final size = info?.contextSize;
        return Material(
          color: p.panel,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (goal != null && goal.status != 'cleared') ...[
                const _Inset(SectionLabel('목표')),
                const SizedBox(height: 8),
                _Inset(GoalCard(goal)),
                const SizedBox(height: 22),
              ],
              const _Inset(SectionLabel('컨텍스트')),
              const SizedBox(height: 8),
              _Inset(
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(value: (pct ?? 0) / 100, minHeight: 4),
                ),
              ),
              const SizedBox(height: 6),
              _Inset(
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        size == null
                            ? '아직 정보 없음'
                            : '${_tokens(info?.contextTokens?.toDouble() ?? (pct ?? 0) / 100 * size)} / ${_tokens(size.toDouble())} 토큰',
                        style: TextStyle(fontSize: 12, color: p.muted),
                      ),
                    ),
                    Text(pct == null ? '' : '${pct.round()}%', style: TextStyle(fontSize: 12, color: p.muted)),
                  ],
                ),
              ),
              if (todos.isNotEmpty) ...[const SizedBox(height: 22), _Plan(todos)],
              if (info != null && info.workflows.isNotEmpty) ...[
                const SizedBox(height: 22),
                FoldSection(
                  id: 'workflows',
                  title: info.runningWorkflows > 0
                      ? '워크플로 · ${info.runningWorkflows}개 실행 중'
                      : '워크플로 · ${info.workflows.length}',
                  children: [WorkflowList(ctl: ctl, runs: info.workflows, limit: 4)],
                ),
              ],
              if (info != null && info.agents.isNotEmpty) ...[
                const SizedBox(height: 22),
                FoldSection(
                  id: 'agents',
                  title: info.runningAgents > 0 ? '에이전트 · ${info.runningAgents}개 실행 중' : '에이전트 · ${info.agents.length}',
                  children: [AgentList(ctl: ctl, agents: info.agents, limit: 4)],
                ),
              ],
              if (info != null && info.tasks.isNotEmpty) ...[
                const SizedBox(height: 22),
                FoldSection(
                  id: 'tasks',
                  title: info.runningTasks > 0 ? '백그라운드 · ${info.runningTasks}개 실행 중' : '백그라운드 · ${info.tasks.length}',
                  children: [TaskList(ctl: ctl, tasks: info.tasks, limit: 4)],
                ),
              ],
              if (info != null && info.artifacts.isNotEmpty) ...[
                const SizedBox(height: 22),
                FoldSection(
                  id: 'artifacts',
                  title: '아티팩트 · ${info.artifacts.length}',
                  children: [
                    ClampedColumn(id: 'artifacts', children: [for (final a in info.artifacts) _ArtifactRow(a)]),
                  ],
                ),
              ],
              const SizedBox(height: 22),
              _Ports(
                conn: ctl.server,
                shared: info?.ports ?? const [],
                agent: agentName(ctl.server, info?.agent, short: true),
                cwd: info?.cwd ?? projectPath,
              ),
              const SizedBox(height: 22),
              FoldSection(
                id: 'files',
                title: '바뀐 파일 · ${files.length}',
                children: [
                  if (files.isEmpty) _Inset(Text('아직 없음', style: TextStyle(fontSize: 12, color: p.muted))),
                  ClampedColumn(id: 'files', visible: 7, children: _rows(context, info?.cwd ?? projectPath)),
                ],
              ),
              const SizedBox(height: 22),
              const _Inset(SectionLabel('세션')),
              const SizedBox(height: 8),
              _kv(context, '권한', PermissionMode.label(info?.permissionMode), danger: info?.bypass ?? false),
              _kv(context, '모델', info?.modelName ?? info?.model ?? '기본값'),
              if (info?.branch != null) _kv(context, '브랜치', info!.branch!, monospace: true),
              if (info != null && (info.linesAdded > 0 || info.linesRemoved > 0))
                _kv(
                  context,
                  '변경',
                  '+${info.linesAdded} −${info.linesRemoved}',
                  value: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('+${info.linesAdded}', style: mono(context, color: p.green)),
                      Text(' −${info.linesRemoved}', style: mono(context, color: p.red)),
                    ],
                  ),
                ),
              _kv(
                context,
                '상태',
                StatusIcon.label(info?.state ?? SessionState.exited, agents: info?.agentsOnly ?? false),
                leading: StatusIcon(info?.state ?? SessionState.exited, agents: info?.agentsOnly ?? false),
              ),
              if (onTerminal != null) ...[
                const SizedBox(height: 16),
                _Inset(
                  OutlinedButton.icon(
                    onPressed: onTerminal,
                    icon: const Icon(Icons.terminal, size: 16),
                    label: const Text('터미널 열기'),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  static String _tokens(double n) => n >= 1000000
      ? '${(n / 1000000).toStringAsFixed(n % 1000000 == 0 ? 0 : 1)}M'
      : n >= 1000
      ? '${(n / 1000).round()}k'
      : n.round().toString();

  static String _relative(String path, String? base) {
    if (base != null && path.startsWith('$base/')) return path.substring(base.length + 1);
    return shortPath(path);
  }

  /// A "key  value" line of the session section. [leading] is a mark
  /// before the value (the bypass shield, the state's icon); [value]
  /// draws the value in place of the plain text [v].
  Widget _kv(
    BuildContext context,
    String k,
    String v, {
    bool danger = false,
    bool monospace = false,
    Widget? leading,
    Widget? value,
  }) {
    final p = Palette.of(context);
    final mark = leading ?? (danger ? const BypassMark() : null);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: rowInset, vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(k, style: TextStyle(fontSize: 12, color: p.muted)),
          ),
          if (mark != null) Padding(padding: const EdgeInsets.only(top: 2, right: 4), child: mark),
          Expanded(
            child:
                value ??
                Text(v, style: monospace ? mono(context) : TextStyle(fontSize: 12, color: danger ? p.red : p.text)),
          ),
        ],
      ),
    );
  }
}

/// Claude's plan (the newest TodoWrite), folded like the other sections:
/// a few steps from the one under way, the rest behind "더 보기", each
/// held to two lines.
class _Plan extends StatelessWidget {
  const _Plan(this.todos);
  final List<Map> todos;

  @override
  Widget build(BuildContext context) {
    final done = todos.where((t) => t['status'] == 'completed').length;
    // The window starts a step before the first one not done, so the step
    // under way is in view; the done ones before it go behind the fold.
    final current = todos.indexWhere((t) => t['status'] != 'completed');
    final start = current <= 1 ? 0 : current - 1;
    final ordered = [...todos.skip(start), ...todos.take(start)];
    return FoldSection(
      id: 'plan',
      title: '계획 · $done/${todos.length}',
      children: [
        ClampedColumn(id: 'todos', visible: 6, children: [for (final t in ordered) _Inset(_TodoRow(t))]),
      ],
    );
  }
}

/// A step of the plan in two lines at most; the whole of it on hover or a
/// long press.
class _TodoRow extends StatelessWidget {
  const _TodoRow(this.todo);
  final Map todo;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final status = todo['status'];
    final (glyph, color) = switch (status) {
      'completed' => ('✓', p.green),
      'in_progress' => ('◐', p.accent),
      _ => ('○', p.muted),
    };
    final text = '${todo['content'] ?? todo['activeForm'] ?? ''}';
    final line = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 18,
            child: Text(glyph, style: TextStyle(color: color)),
          ),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: status == 'completed' ? p.muted : p.text,
                decoration: status == 'completed' ? TextDecoration.lineThrough : null,
              ),
            ),
          ),
        ],
      ),
    );
    if (text.length < 60) return line;
    return Tooltip(message: text, waitDuration: rowTooltipWait, child: line);
  }
}

/// Lines a plain (non-row) part of the inspector up with the rows and the
/// fold headers, which sit [rowInset] in.
class _Inset extends StatelessWidget {
  const _Inset(this.child);
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: rowInset),
    child: child,
  );
}

/// The session's ports: those the agent shared, then those the
/// user opened; each opens in the app.
class _Ports extends StatelessWidget {
  const _Ports({required this.conn, required this.shared, required this.agent, this.cwd});
  final ServerConn conn;
  final List<SharedPort> shared;
  final String agent;
  final String? cwd;

  void _open(BuildContext context, int port, String path, {bool external = false}) =>
      guard(context, () => previewPort(context, conn, port, path: path, external: external));

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: conn.ports,
      builder: (context, _) {
        final sharedPorts = {for (final s in shared) s.port};
        final opened = [
          for (final port in conn.ports.opened)
            if (!sharedPorts.contains(port)) port,
        ];
        final count = shared.length + opened.length;
        final sharingAgent = josa(agent, '이', '가');
        Widget row({required int port, required String path, required String title, bool isShared = false}) => HoverTile(
          chevron: false,
          tooltip: '$title · 눌러서 앱에서 열기',
          onTap: () => _open(context, port, path),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: rowInset, vertical: 4),
            child: Row(
              children: [
                Icon(isShared ? Icons.public : Icons.lan_outlined, size: 14, color: isShared ? p.accent : p.muted),
                const SizedBox(width: 8),
                Text(':$port', style: mono(context, color: isShared ? p.accent : p.text)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                ),
                const SizedBox(width: 6),
                IconBtn(
                  icon: Icons.open_in_new,
                  tooltip: '브라우저로 열기',
                  size: 14,
                  onPressed: () => _open(context, port, path, external: true),
                ),
              ],
            ),
          ),
        );
        return FoldSection(
          id: 'ports',
          title: '포트 · $count',
          trailing: IconBtn(
            icon: Icons.add,
            tooltip: '포트 열기',
            size: 14,
            onPressed: () => showPorts(context, conn, cwd: cwd),
          ),
          children: [
            if (count == 0)
              _Inset(Text('$sharingAgent 공유하거나 직접 연 포트가 여기 나옵니다', style: TextStyle(fontSize: 12, color: p.muted))),
            // A few, the rest behind "더 보기" like the other sections.
            ClampedColumn(
              id: 'ports',
              visible: 3,
              children: [
                for (final s in shared)
                  row(
                    port: s.port,
                    path: s.path,
                    title: s.label.isEmpty ? '$sharingAgent 공유' : '${s.label} · $sharingAgent 공유',
                    isShared: true,
                  ),
                for (final port in opened) row(port: port, path: '/', title: '직접 연 포트'),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// A page Claude published: opens in the browser, where claude.ai knows
/// the user (an artifact is private to them).
class _ArtifactRow extends StatelessWidget {
  const _ArtifactRow(this.a);
  final ArtifactInfo a;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final meta = [
      if (a.version > 0) '버전 ${a.version}',
      if (a.updatedAt != null) relativeTime(a.updatedAt!),
    ].join(' · ');
    return HoverTile(
      chevron: false,
      tooltip: '눌러서 브라우저로 열기 · ${a.url}',
      onTap: () => guard(context, () => openExternal(a.url)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: rowInset, vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(Icons.article_outlined, size: 14, color: p.accent),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    a.title?.isNotEmpty ?? false ? a.title! : a.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                  if (meta.isNotEmpty)
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            IconBtn(
              icon: Icons.copy,
              tooltip: '링크 복사',
              size: 14,
              onPressed: () {
                Clipboard.setData(ClipboardData(text: a.url));
                showToast(context, '링크를 복사했습니다');
              },
            ),
          ],
        ),
      ),
    );
  }
}

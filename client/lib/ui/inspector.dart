// The session inspector: context use, Claude's plan, files it changed,
// and the session's settings, beside the conversation.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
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

class Inspector extends StatelessWidget {
  const Inspector({super.key, required this.ctl, this.onTerminal, this.projectPath});
  final SessionController ctl;
  final VoidCallback? onTerminal;
  final String? projectPath;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: ctl,
      builder: (context, _) {
        final info = ctl.info;
        final todos = latestTodos(ctl.events);
        final goal = Goal.latest(ctl.events);
        final files = fileChanges(ctl.events, ctl.results);
        final pct = info?.contextPercent;
        final size = info?.contextSize;
        return Container(
          color: p.panel,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (goal != null && goal.status != 'cleared') ...[
                const SectionLabel('목표'),
                const SizedBox(height: 8),
                GoalCard(goal),
                const SizedBox(height: 22),
              ],
              const SectionLabel('컨텍스트'),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(value: (pct ?? 0) / 100, minHeight: 6),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      size == null
                          ? '아직 정보 없음'
                          : '${_tokens((pct ?? 0) / 100 * size)} / ${_tokens(size.toDouble())} 토큰',
                      style: TextStyle(fontSize: 12, color: p.muted),
                    ),
                  ),
                  Text(pct == null ? '' : '${pct.round()}%', style: TextStyle(fontSize: 12, color: p.muted)),
                ],
              ),
              if (todos.isNotEmpty) ...[
                const SizedBox(height: 22),
                const SectionLabel('계획'),
                const SizedBox(height: 6),
                for (final t in todos) TodoLine(t),
              ],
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
              _Ports(conn: ctl.server, shared: info?.ports ?? const [], cwd: info?.cwd ?? projectPath),
              const SizedBox(height: 22),
              FoldSection(
                id: 'files',
                title: '바뀐 파일 · ${files.length}',
                children: [
                  if (files.isEmpty) Text('아직 없음', style: TextStyle(fontSize: 12, color: p.muted)),
                  ClampedColumn(
                    id: 'files',
                    visible: 7,
                    children: [
                      for (final f in files.reversed)
                        Tooltip(
                          message: f.path,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    _relative(f.path, info?.cwd ?? projectPath),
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
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 22),
              const SectionLabel('세션'),
              const SizedBox(height: 8),
              _kv(context, '권한', PermissionMode.label(info?.permissionMode), danger: info?.bypass ?? false),
              _kv(context, '모델', info?.modelName ?? info?.model ?? '기본값'),
              if (info?.branch != null) _kv(context, '브랜치', info!.branch!, monospace: true),
              if (info != null && (info.linesAdded > 0 || info.linesRemoved > 0))
                _kv(context, '변경', '+${info.linesAdded} −${info.linesRemoved}'),
              _kv(context, '상태', StatusIcon.label(info?.state ?? SessionState.exited)),
              if (onTerminal != null) ...[
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: onTerminal,
                  icon: const Icon(Icons.terminal, size: 16),
                  label: const Text('터미널 열기'),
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

  Widget _kv(BuildContext context, String k, String v, {bool danger = false, bool monospace = false}) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(k, style: TextStyle(fontSize: 12, color: p.muted)),
          ),
          if (danger) const Padding(padding: EdgeInsets.only(top: 2, right: 4), child: BypassMark()),
          Expanded(
            child: Text(v, style: monospace ? mono(context) : TextStyle(fontSize: 12, color: danger ? p.red : p.text)),
          ),
        ],
      ),
    );
  }
}

/// The session's ports: those Claude shared (share_port), then those the
/// user opened; each opens in the app.
class _Ports extends StatelessWidget {
  const _Ports({required this.conn, required this.shared, this.cwd});
  final ServerConn conn;
  final List<SharedPort> shared;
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
        Widget row({required int port, required String path, required String title, bool claude = false}) => HoverTile(
          chevron: false,
          tooltip: '눌러서 앱에서 열기',
          onTap: () => _open(context, port, path),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              children: [
                Icon(claude ? Icons.public : Icons.lan_outlined, size: 14, color: claude ? p.accent : p.muted),
                const SizedBox(width: 8),
                Text(':$port', style: mono(context, color: claude ? p.accent : p.text)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                ),
                IconBtn(
                  icon: Icons.open_in_new,
                  tooltip: '브라우저로 열기',
                  size: 13,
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
            if (count == 0) Text('Claude가 공유하거나 직접 연 포트가 여기 나옵니다', style: TextStyle(fontSize: 12, color: p.muted)),
            for (final s in shared)
              row(
                port: s.port,
                path: s.path,
                title: s.label.isEmpty ? 'Claude가 공유' : '${s.label} · Claude가 공유',
                claude: true,
              ),
            for (final port in opened) row(port: port, path: '/', title: '직접 연 포트'),
          ],
        );
      },
    );
  }
}

/// Which inspector sections are folded, by id: the same in every session.
final _folded = <String, bool>{};

/// An inspector section that folds to its title: a click on the title (or
/// its chevron) folds or unfolds it.
class FoldSection extends StatefulWidget {
  const FoldSection({super.key, required this.id, required this.title, required this.children, this.trailing});
  final String id;
  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  State<FoldSection> createState() => _FoldSectionState();
}

class _FoldSectionState extends State<FoldSection> {
  bool get _folded_ => _folded[widget.id] ?? false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final folded = _folded_;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Tooltip(
                message: folded ? '펼치기' : '접기',
                waitDuration: const Duration(milliseconds: 600),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onEnter: (_) => setState(() => _hover = true),
                  onExit: (_) => setState(() => _hover = false),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _folded[widget.id] = !folded),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 100),
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                      decoration: BoxDecoration(
                        color: _hover ? p.text.withValues(alpha: 0.06) : Colors.transparent,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Row(
                        children: [
                          AnimatedRotation(
                            turns: folded ? -0.25 : 0,
                            duration: const Duration(milliseconds: 120),
                            child: Icon(Icons.expand_more, size: 14, color: _hover ? p.text : p.muted),
                          ),
                          const SizedBox(width: 4),
                          Expanded(child: SectionLabel(widget.title, color: _hover ? p.text : null)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ?widget.trailing,
          ],
        ),
        if (!folded) ...[const SizedBox(height: 4), ...widget.children],
      ],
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
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Icon(Icons.article_outlined, size: 15, color: p.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    a.title?.isNotEmpty ?? false ? a.title! : a.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  if (meta.isNotEmpty) Text(meta, style: TextStyle(fontSize: 11, color: p.muted)),
                ],
              ),
            ),
            IconBtn(
              icon: Icons.copy,
              tooltip: '링크 복사',
              size: 13,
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

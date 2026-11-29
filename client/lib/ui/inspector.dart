// The session inspector: context use, Claude's plan, files it changed,
// and the session's settings, beside the conversation.
import 'package:flutter/material.dart';

import 'dart:async';

import '../core/models.dart';
import '../state/port_forward.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'agents.dart';
import 'goal.dart';
import 'ports_screen.dart';
import 'tasks.dart';
import 'theme.dart';
import 'timeline.dart';
import 'widgets.dart';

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
              if (info != null && info.agents.isNotEmpty) ...[
                const SizedBox(height: 22),
                SectionLabel(
                  info.runningAgents > 0 ? '에이전트 · ${info.runningAgents}개 실행 중' : '에이전트 · ${info.agents.length}',
                ),
                const SizedBox(height: 4),
                AgentList(ctl: ctl, agents: info.agents, limit: 8),
              ],
              if (info != null && info.tasks.isNotEmpty) ...[
                const SizedBox(height: 22),
                SectionLabel(
                  info.runningTasks > 0 ? '백그라운드 · ${info.runningTasks}개 실행 중' : '백그라운드 · ${info.tasks.length}',
                ),
                const SizedBox(height: 4),
                TaskList(ctl: ctl, tasks: info.tasks, limit: 8),
              ],
              const SizedBox(height: 22),
              _Ports(conn: ctl.server, shared: info?.ports ?? const [], cwd: info?.cwd ?? projectPath),
              const SizedBox(height: 22),
              SectionLabel('바뀐 파일 · ${files.length}'),
              const SizedBox(height: 6),
              if (files.isEmpty) Text('아직 없음', style: TextStyle(fontSize: 12, color: p.muted)),
              for (final f in files.reversed.take(30))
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

/// The session's ports: those Claude shared, then others listening on the
/// server from the session's folder; each opens in the app.
class _Ports extends StatefulWidget {
  const _Ports({required this.conn, required this.shared, this.cwd});
  final ServerConn conn;
  final List<SharedPort> shared;
  final String? cwd;

  @override
  State<_Ports> createState() => _PortsState();
}

class _PortsState extends State<_Ports> {
  List<ListeningPort> _listening = const [];
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 5), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (!widget.conn.connected) return;
    try {
      final ps = await widget.conn.listPorts();
      if (mounted) setState(() => _listening = ps);
    } catch (_) {
      // An rcld without port.list, or a dropped connection: shared ones only.
    }
  }

  bool _fromHere(ListeningPort p) {
    final c = widget.cwd, d = p.cwd;
    return c != null && d != null && (d == c || d.startsWith('$c/'));
  }

  void _open(int port, String path, {bool external = false}) =>
      guard(context, () => previewPort(context, widget.conn, port, path: path, external: external));

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final shared = {for (final s in widget.shared) s.port};
    final here = [
      for (final x in _listening)
        if (!shared.contains(x.port) && _fromHere(x)) x,
    ]..sort((a, b) => a.port.compareTo(b.port));
    final count = widget.shared.length + here.length;
    Widget row({required int port, required String path, required String title, String? sub, bool claude = false}) =>
        HoverTile(
          chevron: false,
          tooltip: '눌러서 앱에서 열기',
          onTap: () => _open(port, path),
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
                    sub == null ? title : '$title · $sub',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                ),
                IconBtn(
                  icon: Icons.open_in_new,
                  tooltip: '브라우저로 열기',
                  size: 13,
                  onPressed: () => _open(port, path, external: true),
                ),
              ],
            ),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionLabel(
          '포트 · $count',
          trailing: IconBtn(
            icon: Icons.list_alt,
            tooltip: '서버의 모든 포트',
            size: 14,
            onPressed: () => showPorts(context, widget.conn, cwd: widget.cwd),
          ),
        ),
        const SizedBox(height: 6),
        if (count == 0) Text('열린 포트 없음', style: TextStyle(fontSize: 12, color: p.muted)),
        for (final s in widget.shared)
          row(
            port: s.port,
            path: s.path,
            title: s.label.isEmpty ? 'Claude가 공유' : s.label,
            sub: s.label.isEmpty ? null : 'Claude가 공유',
            claude: true,
          ),
        for (final x in here) row(port: x.port, path: '/', title: x.process ?? '서버', sub: x.command),
      ],
    );
  }
}

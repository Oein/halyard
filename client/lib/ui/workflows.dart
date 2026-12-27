// Claude Code's workflow runs: a script running many agents, shown as its
// terminal shows them, with each run's phases and agents.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'agents.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

/// Tokens as the terminal writes them: 848.6k, 1.0m, 950.
String tokenCount(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}m';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
  return '$n';
}

/// "3/4 · 23분 16초 · 848.6k 토큰", ticking while the run goes on.
String runLine(WorkflowRun r, {DateTime? now}) {
  final start = r.startedAt;
  final end = r.running ? (now ?? DateTime.now()) : (r.endedAt ?? now ?? DateTime.now());
  return [
    '${r.done}/${r.total}',
    if (start != null) elapsed(end.difference(start)),
    '${tokenCount(r.tokens)} 토큰',
  ].join(' · ');
}

String runStatus(WorkflowRun r) => switch (r.status) {
  _ when r.running => '실행 중',
  'completed' => '완료',
  'failed' => '실패',
  'killed' => '중단됨',
  'stopped' => '멈춤',
  final s? => s,
  null => '',
};

/// Rebuilds every second while [on]: clocks of things under way.
class Ticking extends StatefulWidget {
  const Ticking({super.key, required this.on, required this.builder});
  final bool on;
  final WidgetBuilder builder;

  @override
  State<Ticking> createState() => _TickingState();
}

class _TickingState extends State<Ticking> {
  Timer? _t;

  void _sync() {
    if (widget.on && _t == null) {
      _t = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } else if (!widget.on) {
      _t?.cancel();
      _t = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant Ticking old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// The run's mark: a spinner while it runs, else how it ended.
class RunMark extends StatelessWidget {
  const RunMark(this.r, {super.key, this.size = 13});
  final WorkflowRun r;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    if (r.running) {
      return AgentsPulse(size: size);
    }
    return Icon(
      r.failed
          ? Icons.error_outline
          : (r.status == 'completed' ? Icons.check_circle_outline : Icons.stop_circle_outlined),
      size: size + 1,
      color: r.failed ? p.red : (r.status == 'completed' ? p.green : p.muted),
    );
  }
}

/// A run's progress bar: agents returned of agents started.
class RunBar extends StatelessWidget {
  const RunBar(this.r, {super.key});
  final WorkflowRun r;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: LinearProgressIndicator(
        value: r.total == 0 ? 0 : r.done / r.total,
        minHeight: 4,
        color: r.failed ? p.red : (r.running ? p.accent : p.green),
      ),
    );
  }
}

/// One run in a list: name, bar, "3/4 · time · tokens", its phase.
class WorkflowRow extends StatelessWidget {
  const WorkflowRow({super.key, required this.r, required this.onTap});
  final WorkflowRun r;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return HoverTile(
      onTap: onTap,
      tooltip: [r.name, if ((r.description ?? '').isNotEmpty) r.description!, '눌러서 단계와 에이전트 보기'].join('\n'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 2), child: RunMark(r)),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    r.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 4),
                  RunBar(r),
                  const SizedBox(height: 3),
                  Ticking(
                    on: r.running,
                    builder: (_) => Text(
                      [
                        runLine(r),
                        if (r.running && r.phase != null) r.phase!,
                        if (!r.running) runStatus(r),
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The session's runs, running first, then the newest.
class WorkflowList extends StatelessWidget {
  const WorkflowList({super.key, required this.ctl, required this.runs, this.limit});
  final SessionController ctl;
  final List<WorkflowRun> runs;

  /// Shows the running rows, this many at most, the next fading into
  /// "더 보기". Without it the list scrolls on its own and builds only the
  /// rows in view (the all-runs panel).
  final int? limit;

  @override
  Widget build(BuildContext context) {
    final sorted = [...runs.where((r) => r.running), ...runs.where((r) => !r.running).toList().reversed];
    Widget row(WorkflowRun r) => WorkflowRow(r: r, onTap: () => showWorkflow(context, ctl, r.id));
    if (limit == null) {
      return ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: sorted.length,
        itemBuilder: (context, i) => row(sorted[i]),
      );
    }
    final running = runs.where((r) => r.running).length;
    return ClampedColumn(
      id: 'workflows',
      visible: math.min(running, limit!),
      children: [for (final r in sorted) row(r)],
    );
  }
}

/// A run's detail: what it is, its phases, and its agents phase by phase,
/// each opening its conversation. Follows the session as the run goes on.
void showWorkflow(BuildContext context, SessionController ctl, String id) => showPanel<void>(
  context,
  ListenableBuilder(
    listenable: ctl,
    builder: (context, _) {
      final r = ctl.info?.workflows.where((w) => w.id == id).firstOrNull;
      return Scaffold(
        appBar: PanelHeader(title: r?.name ?? '워크플로'),
        body: r == null
            ? const EmptyState(icon: Icons.account_tree_outlined, title: '워크플로를 찾을 수 없습니다')
            : _RunDetail(ctl: ctl, r: r),
      );
    },
  ),
  width: 640,
  height: 640,
);

class _RunDetail extends StatelessWidget {
  const _RunDetail({required this.ctl, required this.r});
  final SessionController ctl;
  final WorkflowRun r;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    // Phases as the script names them, then any the agents ran under that
    // it does not.
    final phases = [
      ...r.phases,
      for (final a in r.agents)
        if (a.phase != null && !r.phases.contains(a.phase)) a.phase!,
    ].toSet().toList();
    // Phases before the one it is in (or stopped in) are done; a completed
    // run did them all, one under way with no agent yet none.
    final current = r.running ? r.phase : null;
    final stop = r.running || r.failed || r.status == 'stopped' ? r.phase : null;
    final reached = stop == null
        ? (r.running || r.failed || r.status == 'stopped' ? 0 : phases.length)
        : (phases.indexOf(stop) < 0 ? 0 : phases.indexOf(stop));
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        if (r.description != null && r.description!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            // A finished run's description is its summary, which can run to
            // a report: its first lines, the rest behind "더 보기", so the
            // status and the phases stay near the top.
            child: ClampedText(r.description!, maxLines: 4, style: TextStyle(fontSize: 13, color: p.text)),
          ),
        Row(
          children: [
            RunMark(r),
            const SizedBox(width: 8),
            Expanded(
              child: Ticking(
                on: r.running,
                builder: (_) => Text('${runStatus(r)} · ${runLine(r)}', style: TextStyle(fontSize: 12, color: p.muted)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        RunBar(r),
        for (final (i, ph) in phases.indexed) ...[
          const SizedBox(height: 18),
          Row(
            children: [
              Icon(
                ph == current
                    ? Icons.radio_button_checked
                    : (!r.running && ph == r.phase && (r.failed || r.status == 'stopped'))
                    ? Icons.error_outline
                    : (i < reached ? Icons.check_circle : Icons.radio_button_unchecked),
                size: 14,
                color: ph == current
                    ? p.accent
                    : (!r.running && ph == r.phase && (r.failed || r.status == 'stopped'))
                    ? p.red
                    : (i < reached ? p.green : p.muted),
              ),
              const SizedBox(width: 6),
              Expanded(child: SectionLabel(ph)),
            ],
          ),
          const SizedBox(height: 4),
          for (final a in r.agents.where((a) => a.phase == ph)) _RunAgent(ctl: ctl, a: a),
          if (!r.agents.any((a) => a.phase == ph))
            Padding(
              padding: const EdgeInsets.only(left: 20, top: 2),
              child: Text('아직 시작한 에이전트 없음', style: TextStyle(fontSize: 12, color: p.muted)),
            ),
        ],
        if (r.agents.any((a) => a.phase == null)) ...[
          const SizedBox(height: 18),
          const Padding(padding: EdgeInsets.only(left: 20), child: SectionLabel('그 밖의 에이전트')),
          const SizedBox(height: 4),
          for (final a in r.agents.where((a) => a.phase == null)) _RunAgent(ctl: ctl, a: a),
        ],
      ],
    );
  }
}

class _RunAgent extends StatelessWidget {
  const _RunAgent({required this.ctl, required this.a});
  final SessionController ctl;
  final AgentInfo a;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return HoverTile(
      onTap: () => showAgent(context, ctl, a),
      tooltip: '${a.description ?? a.id}\n${a.running ? '눌러서 진행 상황 보기' : '눌러서 이 에이전트의 대화 보기'}',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 6, 6, 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: a.running
                  ? const AgentsPulse(size: 13)
                  : a.unfinished
                  ? Tooltip(
                      message: '실행이 끝나기 전에 돌려주지 못했습니다',
                      child: Icon(Icons.cancel_outlined, size: 14, color: p.muted),
                    )
                  : Icon(Icons.check_circle_outline, size: 14, color: p.green),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    a.description ?? a.id,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                  if (a.running && (a.activity ?? '').isNotEmpty)
                    Text(
                      a.activity!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(context, color: p.muted).copyWith(fontSize: 11),
                    ),
                ],
              ),
            ),
            if (a.modelName != null || a.tokens > 0) ...[
              const SizedBox(width: 6),
              Container(
                constraints: const BoxConstraints(maxWidth: 180),
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  [?a.modelName, if (a.tokens > 0) '${tokenCount(a.tokens)} 토큰'].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: p.muted),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The session's workflow runs, in a panel.
void showWorkflows(BuildContext context, SessionController ctl) => showPanel<void>(
  context,
  Scaffold(
    appBar: const PanelHeader(title: '워크플로'),
    body: ListenableBuilder(
      listenable: ctl,
      builder: (context, _) => WorkflowList(ctl: ctl, runs: ctl.info?.workflows ?? const []),
    ),
  ),
  width: 560,
  height: 560,
);

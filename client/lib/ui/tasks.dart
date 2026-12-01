// Background shells and monitors Claude started: a list of them, and one
// task's output as it grows.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'agents.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';
import 'workflows.dart';

void showTask(BuildContext context, SessionController ctl, TaskInfo t) =>
    showPanel<void>(context, TaskScreen(ctl: ctl, task: t), width: 820, height: 640);

/// All of a session's background tasks, for phones and narrow windows.
void showTasks(BuildContext context, SessionController ctl) => showPanel<void>(
  context,
  Scaffold(
    appBar: const PanelHeader(title: '백그라운드 작업'),
    body: ListenableBuilder(
      listenable: ctl,
      builder: (context, _) {
        final tasks = ctl.info?.tasks ?? const [];
        if (tasks.isEmpty) {
          return const EmptyState(icon: Icons.terminal, title: '이 세션에서 띄운 백그라운드 작업이 없습니다');
        }
        return TaskList(ctl: ctl, tasks: tasks);
      },
    ),
  ),
  width: 560,
  height: 560,
);

/// Running tasks first, then the rest, newest first. The running ones'
/// clocks tick, each on its own.
class TaskList extends StatelessWidget {
  const TaskList({super.key, required this.ctl, required this.tasks, this.limit});
  final SessionController ctl;
  final List<TaskInfo> tasks;

  /// Shows the running rows, this many at most, the next fading into
  /// "더 보기". Without it the list scrolls on its own and builds only the
  /// rows in view (the all-tasks panel, with hundreds of them).
  final int? limit;

  @override
  Widget build(BuildContext context) {
    final running = tasks.where((t) => t.running).toList().reversed;
    final done = tasks.where((x) => !x.running).toList().reversed;
    final sorted = [...running, ...done];
    Widget row(TaskInfo t) => _TaskRow(t: t, onTap: () => showTask(context, ctl, t));
    if (limit == null) {
      return ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: sorted.length,
        itemBuilder: (context, i) => row(sorted[i]),
      );
    }
    return ClampedColumn(
      id: 'tasks',
      visible: math.min(running.length, limit!),
      children: [for (final t in sorted) row(t)],
    );
  }
}

String _taskTitle(TaskInfo t) => (t.description ?? '').isNotEmpty ? t.description! : (t.command ?? t.id);

class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.t, required this.onTap});
  final TaskInfo t;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    String meta() {
      final start = t.startedAt;
      final end = t.running ? DateTime.now() : t.endedAt;
      return [
        t.monitor ? 'monitor' : 'shell',
        if (t.monitor && t.events > 0) '이벤트 ${t.events}개',
        if (!t.running && t.status != null) _status(t.status!),
        if (start != null && end != null) elapsed(end.difference(start)),
      ].join(' · ');
    }

    return HoverTile(
      onTap: onTap,
      tooltip: '${_taskTitle(t)}\n눌러서 명령과 출력 보기',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: t.running
                  ? const Spinner(size: 13)
                  : Icon(
                      t.failed ? Icons.error_outline : Icons.check_circle_outline,
                      size: 14,
                      color: t.failed ? p.red : p.green,
                    ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _taskTitle(t),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                  // Only the clock ticks, not the row around it.
                  Ticking(
                    on: t.running,
                    builder: (_) => Text(
                      meta(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
                  ),
                  if (t.running && (t.lastEvent ?? '').isNotEmpty)
                    Text(
                      t.lastEvent!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(context, color: p.muted).copyWith(fontSize: 11),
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

String _status(String s) => switch (s) {
  'completed' => '완료',
  'failed' => '실패',
  'killed' || 'stopped' => '중지됨',
  _ => s,
};

/// A task's command and the end of its output, refreshed while it runs.
class TaskScreen extends StatefulWidget {
  const TaskScreen({super.key, required this.ctl, required this.task});
  final SessionController ctl;
  final TaskInfo task;

  @override
  State<TaskScreen> createState() => _TaskScreenState();
}

class _TaskScreenState extends State<TaskScreen> {
  late TaskInfo _task = widget.task;
  String? _text;
  bool _truncated = false;
  Object? _error;
  Timer? _poll;
  bool _loading = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_task.running) _load();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      final (t, text, truncated) = await widget.ctl.taskOutput(widget.task.id);
      if (!mounted) return;
      // Follow the output while the view is at its end.
      final atEnd = !_scroll.hasClients || _scroll.position.pixels >= _scroll.position.maxScrollExtent - 24;
      setState(() {
        _task = t;
        _text = text;
        _truncated = truncated;
        _error = null;
      });
      if (atEnd) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = _task;
    final text = _text;
    return Scaffold(
      appBar: PanelHeader(
        title: _taskTitle(t),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Center(
              child: Pill(
                t.running ? '실행 중' : _status(t.status ?? 'completed'),
                color: t.running ? p.accent : (t.failed ? p.red : p.green),
                icon: t.running
                    ? const Spinner(size: 10)
                    : Icon(
                        t.failed
                            ? Icons.error_outline
                            : (t.status == 'killed' || t.status == 'stopped'
                                  ? Icons.stop_circle_outlined
                                  : Icons.check),
                        size: 11,
                        color: t.failed ? p.red : p.green,
                      ),
              ),
            ),
          ),
        ],
      ),
      // A long command (a heredoc script) or summary (a JSON dump) scrolls
      // in a box of its own, so the output below keeps most of the panel.
      body: LayoutBuilder(
        builder: (context, box) {
          final cap = box.maxHeight.isFinite ? box.maxHeight * 0.3 : 240.0;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if ((t.command ?? '').isNotEmpty)
                Container(
                  color: p.panel,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: math.min(isDesktop ? 160 : 120, cap)),
                    child: SingleChildScrollView(
                      primary: false,
                      child: SelectableText(r'$ ' + t.command!, style: mono(context)),
                    ),
                  ),
                ),
              if (!t.running && (t.summary ?? '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: cap),
                    child: SingleChildScrollView(
                      primary: false,
                      child: ClampedText(t.summary!, maxLines: 3, style: TextStyle(fontSize: 12, color: p.muted)),
                    ),
                  ),
                ),
              Expanded(
                child: switch ((text, _error)) {
                  (null, final e?) => EmptyState(icon: Icons.error_outline, title: '출력을 불러오지 못했습니다', body: '$e'),
                  (null, _) => const Center(child: CircularProgressIndicator()),
                  ('', _) => EmptyState(icon: Icons.notes, title: t.running ? '아직 출력이 없습니다' : '출력이 없습니다'),
                  _ => Container(
                    margin: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: p.code,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: SingleChildScrollView(
                      controller: _scroll,
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_truncated)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Text('… 앞부분 생략 (마지막 64KB)', style: TextStyle(fontSize: 11, color: p.muted)),
                            ),
                          SelectableText(text!, style: mono(context)),
                        ],
                      ),
                    ),
                  ),
                },
              ),
            ],
          );
        },
      ),
    );
  }
}

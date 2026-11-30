// Subagents Claude started with the Agent tool: a list of them, and one
// agent's own conversation.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'attachments.dart';
import 'desktop_chrome.dart';
import 'sticky_fold.dart';
import 'theme.dart';
import 'timeline.dart';
import 'widgets.dart';

void showAgent(BuildContext context, SessionController ctl, AgentInfo a) =>
    showPanel<void>(context, AgentScreen(ctl: ctl, agent: a), width: 860, height: 720);

/// All of a session's agents, for phones and narrow windows.
void showAgents(BuildContext context, SessionController ctl) => showPanel<void>(
  context,
  Scaffold(
    appBar: const PanelHeader(title: '에이전트'),
    body: ListenableBuilder(
      listenable: ctl,
      builder: (context, _) {
        final agents = ctl.info?.agents ?? const [];
        if (agents.isEmpty) {
          return const EmptyState(icon: Icons.hub_outlined, title: '이 세션에서 띄운 에이전트가 없습니다');
        }
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [AgentList(ctl: ctl, agents: agents)],
        );
      },
    ),
  ),
  width: 560,
  height: 560,
);

/// "1분 12초", "8초".
String elapsed(Duration d) {
  if (d.inHours > 0) return '${d.inHours}시간 ${d.inMinutes % 60}분';
  if (d.inMinutes > 0) return '${d.inMinutes}분 ${d.inSeconds % 60}초';
  return '${d.inSeconds < 0 ? 0 : d.inSeconds}초';
}

/// Running agents first, then the rest, newest first. The running ones'
/// clocks tick.
class AgentList extends StatefulWidget {
  const AgentList({super.key, required this.ctl, required this.agents, this.limit});
  final SessionController ctl;
  final List<AgentInfo> agents;

  /// Shows the running rows, this many at most, the next fading into
  /// "더 보기".
  final int? limit;

  @override
  State<AgentList> createState() => _AgentListState();
}

class _AgentListState extends State<AgentList> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.agents.any((a) => a.running)) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final running = widget.agents.where((a) => a.running).toList().reversed;
    final done = widget.agents.where((x) => !x.running).toList().reversed;
    final rows = [
      for (final a in [...running, ...done]) _AgentRow(a: a, onTap: () => showAgent(context, widget.ctl, a)),
    ];
    if (widget.limit == null) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
    return ClampedColumn(id: 'agents', visible: math.min(running.length, widget.limit!), children: rows);
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({required this.a, required this.onTap});
  final AgentInfo a;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final start = a.startedAt;
    final end = a.running ? DateTime.now() : a.updatedAt;
    final meta = [
      a.type ?? 'agent',
      if (a.tools > 0) '도구 ${a.tools}회',
      if (start != null && end != null) elapsed(end.difference(start)),
    ].join(' · ');
    return HoverTile(
      onTap: onTap,
      tooltip: '${a.description ?? a.id}\n${a.running ? '눌러서 진행 상황 보기' : '눌러서 이 에이전트의 대화 보기'}',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: a.running
                  ? SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.6, color: p.accent))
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
                  Text(meta, style: TextStyle(fontSize: 11, color: p.muted)),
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
          ],
        ),
      ),
    );
  }
}

/// One agent's conversation, refreshed while it runs.
class AgentScreen extends StatefulWidget {
  const AgentScreen({super.key, required this.ctl, required this.agent});
  final SessionController ctl;
  final AgentInfo agent;

  @override
  State<AgentScreen> createState() => _AgentScreenState();
}

class _AgentScreenState extends State<AgentScreen> {
  late AgentInfo _agent = widget.agent;
  List<TimelineEvent>? _events;
  Object? _error;
  Timer? _poll;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_agent.running) _load();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    try {
      final (a, evs) = await widget.ctl.agent(widget.agent.id);
      if (mounted) {
        setState(() {
          _agent = a;
          _events = evs;
          _error = null;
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
    final evs = _events;
    final results = {
      for (final e in evs ?? const <TimelineEvent>[])
        if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
    };
    final items = evs == null ? const <TimelineItem>[] : buildItems(evs, results, running: _agent.running);
    return Scaffold(
      appBar: PanelHeader(
        title: _agent.description ?? '에이전트',
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Center(
              child: Pill(
                _agent.running ? '실행 중' : '완료',
                color: _agent.running ? p.accent : p.green,
                icon: _agent.running
                    ? SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(strokeWidth: 1.4, color: p.accent),
                      )
                    : Icon(Icons.check, size: 11, color: p.green),
              ),
            ),
          ),
        ],
      ),
      body: switch ((evs, _error)) {
        (null, final e?) => EmptyState(icon: Icons.error_outline, title: '에이전트를 불러오지 못했습니다', body: '$e'),
        (null, _) => const Center(child: CircularProgressIndicator()),
        _ when items.isEmpty => const EmptyState(icon: Icons.hub_outlined, title: '아직 아무것도 하지 않았습니다'),
        _ => AttachmentScope(
          load: widget.ctl.download,
          read: widget.ctl.readPath,
          child: StickyFold(
            padding: 20,
            child: SelectionArea(
              child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                itemCount: items.length,
                itemBuilder: (context, i) {
                  final item = items[items.length - 1 - i];
                  return TimelineTile(item, key: ValueKey(item.seq));
                },
              ),
            ),
          ),
        ),
      },
    );
  }
}

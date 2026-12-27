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
import 'workflows.dart';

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
        return AgentList(ctl: ctl, agents: agents);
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
/// clocks tick, each on its own.
class AgentList extends StatelessWidget {
  const AgentList({super.key, required this.ctl, required this.agents, this.limit});
  final SessionController ctl;
  final List<AgentInfo> agents;

  /// Shows the running rows, this many at most, the next fading into
  /// "더 보기". Without it the list scrolls on its own and builds only the
  /// rows in view (the all-agents panel, with hundreds of them).
  final int? limit;

  @override
  Widget build(BuildContext context) {
    final running = agents.where((a) => a.running).toList().reversed;
    final done = agents.where((x) => !x.running).toList().reversed;
    final sorted = [...running, ...done];
    Widget row(AgentInfo a) => _AgentRow(a: a, onTap: () => showAgent(context, ctl, a));
    if (limit == null) {
      return ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: sorted.length,
        itemBuilder: (context, i) => row(sorted[i]),
      );
    }
    return ClampedColumn(
      id: 'agents',
      visible: math.min(running.length, limit!),
      children: [for (final a in sorted) row(a)],
    );
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({required this.a, required this.onTap});
  final AgentInfo a;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    String meta() {
      final start = a.startedAt;
      final end = a.running ? DateTime.now() : a.updatedAt;
      return [
        a.type ?? 'agent',
        ?a.modelName,
        if (a.stopped) '중지됨',
        if (a.failed) '실패',
        if (a.tools > 0) '도구 ${a.tools}회',
        if (start != null && end != null) elapsed(end.difference(start)),
      ].join(' · ');
    }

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
                  ? const AgentsPulse(size: 13)
                  : a.stopped
                  ? Icon(Icons.stop_circle_outlined, size: 14, color: p.muted)
                  : a.failed
                  ? Icon(Icons.error_outline, size: 14, color: p.red)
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
                  // Only the clock ticks, not the row around it.
                  Ticking(
                    on: a.running,
                    builder: (_) => Text(
                      meta(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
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
          ],
        ),
      ),
    );
  }
}

/// One agent's conversation: its newest part, the rest as the user scrolls
/// up, and what is new while it runs.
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

  /// Names [_events] to the server; null with one that sends them all.
  String? _mark;
  bool _hasOlder = false;
  bool _loadingOlder = false;
  Object? _olderError;

  /// Goes up when [_events] are replaced: a reply asked for before that
  /// does not fit them.
  int _gen = 0;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      // After a failure, only when asked: not again at every pixel.
      if (_olderError == null && _scroll.position.pixels > _scroll.position.maxScrollExtent - 300) _loadOlder();
    });
    _load();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_agent.running) _load();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _replace(AgentPage r) {
    _gen++;
    _agent = r.agent;
    _events = r.events;
    _mark = r.mark;
    _hasOlder = r.hasOlder;
    _olderError = null;
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    final gen = _gen;
    final mark = _mark;
    try {
      final r = await widget.ctl.agent(widget.agent.id, mark: mark);
      if (!mounted || gen != _gen) return;
      setState(() {
        _error = null;
        if (mark == null || r.mark == null || r.reset) return _replace(r);
        _agent = r.agent;
        _events = [..._events!, ...r.events];
        _mark = r.mark;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      _loading = false;
    }
  }

  Future<void> _loadOlder() async {
    if (!_hasOlder || _loadingOlder) return;
    final gen = _gen;
    setState(() {
      _loadingOlder = true;
      _olderError = null;
    });
    try {
      final r = await widget.ctl.agent(widget.agent.id, mark: _mark, beforeSeq: _events!.first.seq);
      if (!mounted || gen != _gen) return;
      setState(() {
        if (r.mark == null || r.reset) return _replace(r);
        // Not its agent: one that has ended stops the polls, and the last
        // events come with them.
        _events = [...r.events, ..._events!];
        _hasOlder = r.hasOlder;
      });
    } catch (e) {
      if (mounted && gen == _gen) setState(() => _olderError = e);
    } finally {
      if (mounted) setState(() => _loadingOlder = false);
    }
  }

  Widget _olderRow(Palette p) => Center(
    child: Padding(
      padding: const EdgeInsets.all(8),
      child: _loadingOlder
          ? const CircularProgressIndicator()
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_olderError != null)
                  Text(
                    '이전 메시지를 불러오지 못했습니다\n$_olderError',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                TextButton(
                  onPressed: _loadOlder,
                  child: Text(_olderError == null ? '이전 메시지 불러오기' : '다시 시도'),
                ),
              ],
            ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final evs = _events;
    final results = {
      for (final e in evs ?? const <TimelineEvent>[])
        if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
    };
    // A result whose call is on an older page waits for it: shown on its
    // own, its row would close and move once the call is there.
    final calls = {
      if (_hasOlder)
        for (final e in evs!)
          if (e.kind == EventKind.toolUse) e.toolUseId,
    };
    final shown = _hasOlder
        ? [
            for (final e in evs!)
              if (e.kind != EventKind.toolResult || e.toolUseId == null || calls.contains(e.toolUseId)) e,
          ]
        : evs;
    final items = shown == null ? const <TimelineItem>[] : buildItems(shown, results, running: _agent.running);
    return Scaffold(
      appBar: PanelHeader(
        title: _agent.description ?? '에이전트',
        actions: [
          if (_agent.modelName case final model?)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 130),
                  child: Tooltip(
                    message: '모델: ${_agent.model}',
                    child: Pill(model, color: p.muted, bold: false),
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Center(
              child: Pill(
                _agent.running ? '실행 중' : (_agent.stopped ? '중지됨' : (_agent.failed ? '실패' : '완료')),
                color: _agent.running ? p.accent : (_agent.stopped ? p.muted : (_agent.failed ? p.red : p.green)),
                icon: _agent.running
                    ? const Spinner(size: 10)
                    : _agent.stopped
                    ? Icon(Icons.stop, size: 11, color: p.muted)
                    : _agent.failed
                    ? Icon(Icons.close, size: 11, color: p.red)
                    : Icon(Icons.check, size: 11, color: p.green),
              ),
            ),
          ),
        ],
      ),
      body: switch ((evs, _error)) {
        (null, final e?) => EmptyState(icon: Icons.error_outline, title: '에이전트를 불러오지 못했습니다', body: '$e'),
        (null, _) => const Center(child: CircularProgressIndicator()),
        _ when items.isEmpty && !_hasOlder => const EmptyState(icon: Icons.hub_outlined, title: '아직 아무것도 하지 않았습니다'),
        _ => AttachmentScope(
          load: widget.ctl.download,
          read: widget.ctl.readPath,
          child: StickyFold(
            padding: 20,
            // The chat's own list: rows kept by item, and found again by
            // seq when a new call lands below them, so a row the user
            // opened stays open across the polls.
            child: TimelineList(
              items: items,
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              older: _hasOlder ? _olderRow(p) : null,
            ),
          ),
        ),
      },
    );
  }
}

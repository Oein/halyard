// The agents' subscription usage, at the foot of the sidebar.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/accounts.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'agent_icon.dart';
import 'theme.dart';
import 'usage_chart.dart';
import 'widgets.dart';

/// "5h", "wk", or the window's length.
String windowLabel(int minutes) => switch (minutes) {
  300 => '5시간',
  10080 => '주간',
  60 => '1시간',
  43200 => '월간',
  _ when minutes % 1440 == 0 => '${minutes ~/ 1440}일',
  _ when minutes % 60 == 0 => '${minutes ~/ 60}시간',
  _ => '$minutes분',
};

/// A limit's name: its window, after what it limits if it says ("Gemini 주간").
String limitLabel(UsageWindow w) => w.label.isEmpty ? windowLabel(w.minutes) : '${w.label} ${windowLabel(w.minutes)}';

/// Time until [t]: "3시간 54분", "6일 7시간", "곧".
String untilLabel(DateTime t, {DateTime? now}) {
  final d = t.difference(now ?? DateTime.now());
  if (d.inMinutes <= 0) return '곧';
  if (d.inDays > 0) return '${d.inDays}일 ${d.inHours % 24}시간';
  if (d.inHours > 0) return '${d.inHours}시간 ${d.inMinutes % 60}분';
  return '${d.inMinutes}분';
}

/// Time until [t] in the shortest way: "2h 53m", "5d 6h", "47m".
String untilShort(DateTime t, {DateTime? now}) {
  final d = t.difference(now ?? DateTime.now());
  if (d.inMinutes <= 0) return 'now';
  if (d.inDays > 0) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  return '${d.inMinutes}m';
}

/// "5h", "wk": a window in the fewest letters.
String windowShort(int minutes) => switch (minutes) {
  300 => '5h',
  10080 => 'wk',
  60 => '1h',
  43200 => 'mo',
  _ when minutes % 1440 == 0 => '${minutes ~/ 1440}d',
  _ when minutes % 60 == 0 => '${minutes ~/ 60}h',
  _ => '${minutes}m',
};

Color _barColor(Palette p, double used) => used >= 90
    ? p.red
    : used >= 70
    ? p.amber
    : p.accent;

class _Bar extends StatelessWidget {
  const _Bar(this.used, {this.width, this.height = 4});
  final double used;
  final double? width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: LinearProgressIndicator(
        value: used / 100,
        minHeight: height,
        backgroundColor: p.border,
        color: _barColor(p, used),
      ),
    );
    return width == null ? bar : SizedBox(width: width, child: bar);
  }
}

/// The agents' usage at the foot of the sidebar, in a line, as Orca shows
/// it: each agent's icon, a bar of its fullest limit, and its limits'
/// percents. On hover (a tap on a phone) the whole of it shows.
class UsageFooter extends StatefulWidget {
  const UsageFooter({super.key, required this.conn, this.agent, this.account});
  final ServerConn conn;

  /// The Claude account of the session in view (null: the server's own).
  final String? account;

  /// The agent of the session in view: the line shows only its usage
  /// (all of them without one, or when it has none to show).
  final String? agent;

  @override
  State<UsageFooter> createState() => _UsageFooterState();
}

class _UsageFooterState extends State<UsageFooter> {
  List<AgentUsage> _shown(List<AgentUsage> rows) {
    final account = widget.account ?? ClaudeAccount.main;
    bool other(AgentUsage u) => u.account != null && u.account!.id != account;
    final mine = rows.where((u) => u.agent == (widget.agent ?? '') && !other(u)).toList();
    if (mine.isNotEmpty) return mine;
    // Nothing known of this one: another account's would pass for it.
    final rest = widget.agent == 'claude' ? rows.where((u) => !other(u)).toList() : rows;
    return rest.isEmpty ? rows : rest;
  }

  final _portal = OverlayPortalController();
  final _link = LayerLink();
  Timer? _hide;
  bool _pinned = false; // opened with a tap

  /// Bumped each time it opens, to play its entrance again.
  int _opened = 0;

  void _show() {
    _hide?.cancel();
    if (!_portal.isShowing) {
      setState(() {
        _opened++;
        _portal.show();
      });
    }
  }

  void _leave() {
    if (_pinned) return;
    _hide?.cancel();
    _hide = Timer(const Duration(milliseconds: 250), () {
      if (mounted && _portal.isShowing) setState(_portal.hide);
    });
  }

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final rows = [
      for (final u in widget.conn.accounts.split(widget.conn.usage))
        if (u.windows.isNotEmpty) u,
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (context) => Stack(
          children: [
            if (_pinned)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    _pinned = false;
                    _portal.hide();
                  }),
                ),
              ),
            CompositedTransformFollower(
              link: _link,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: const Offset(6, -4),
              child: MouseRegion(
                onEnter: (_) => _show(),
                onExit: (_) => _leave(),
                // Comes in with a short fade and rise, each time it opens.
                child: TweenAnimationBuilder<double>(
                  key: ValueKey(_opened),
                  tween: Tween(begin: 0, end: 1),
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  builder: (_, t, child) => Opacity(
                    opacity: t,
                    child: Transform.translate(offset: Offset(0, 6 * (1 - t)), child: child),
                  ),
                  child: UsagePanel(conn: widget.conn),
                ),
              ),
            ),
          ],
        ),
        child: MouseRegion(
          onEnter: (_) => _show(),
          onExit: (_) => _leave(),
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() {
              _pinned = !_portal.isShowing || !_pinned;
              if (_pinned && !_portal.isShowing) _opened++;
              _pinned ? _portal.show() : _portal.hide();
            }),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: p.border)),
              ),
              child: Row(
                children: [
                  for (final (i, u) in _shown(rows).indexed) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Flexible(child: _CompactAgent(u)),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One agent in the footer's line: icon, its fullest limit's bar, percents.
class _CompactAgent extends StatelessWidget {
  const _CompactAgent(this.u);
  final AgentUsage u;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final top = u.windows.map((w) => w.usedPercent).reduce((a, b) => a > b ? a : b);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AgentIcon(u.agent, size: 12),
        const SizedBox(width: 5),
        _Bar(top, width: 22, height: 3),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            u.windows.map((w) => '${w.usedPercent.round()}%').join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: p.muted, fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
      ],
    );
  }
}

/// The whole usage, over the footer: a row per agent (plan, the soonest
/// reset, a bar per limit); hovering one shows its limits in full beside.
class UsagePanel extends StatefulWidget {
  const UsagePanel({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<UsagePanel> createState() => _UsagePanelState();
}

class _UsagePanelState extends State<UsagePanel> {
  String? _detail;
  bool _refreshing = false;

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    try {
      await widget.conn.refreshUsage();
    } catch (_) {
      // an sailboat without it; the list stays
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: widget.conn,
      builder: (context, _) {
        final rows = [
          for (final u in widget.conn.accounts.split(widget.conn.usage))
            if (u.windows.isNotEmpty) u,
        ];
        String name(AgentUsage u) =>
            [widget.conn.agentById(u.agent)?.name ?? u.agent, ?u.account?.name].join(' · ');
        final detail = rows.where((u) => u.key == _detail).firstOrNull;
        // Beside each other where they fit; on a phone stacked, the agent in
        // full above the list, both as wide as the screen allows.
        final room = MediaQuery.sizeOf(context).width - 12;
        final narrow = room < 320 + 6 + 300;
        Widget card(Widget child, {double width = 320}) => Material(
          color: p.panel,
          elevation: 10,
          shadowColor: Colors.black54,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: p.border),
          ),
          child: SizedBox(width: narrow ? math.min(room, 360) : width, child: child),
        );
        final list = card(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 8, 6),
                child: Row(
                  children: [
                    const Text('사용량', style: TextStyle(fontWeight: FontWeight.w600)),
                    Text(' · 모든 에이전트', style: TextStyle(fontSize: 12, color: p.muted)),
                    const Spacer(),
                    _refreshing
                        ? SizedBox.square(
                            dimension: smallControlHeight,
                            child: const Center(child: Spinner(size: 12)),
                          )
                        : IconBtn(icon: Icons.refresh, tooltip: '새로 고침', size: 14, onPressed: _refresh),
                  ],
                ),
              ),
              Divider(height: 1, color: p.border),
              for (final u in rows)
                MouseRegion(
                  onEnter: (_) => setState(() => _detail = u.key),
                  // The hovered row is the one shown in full: its select
                  // fill is the hover.
                  child: InkWell(
                    hoverColor: Colors.transparent,
                    onTap: () => setState(() => _detail = _detail == u.key ? null : u.key),
                    child: Ink(
                      color: _detail == u.key ? p.select : null,
                      padding: const EdgeInsets.fromLTRB(14, 9, 8, 9),
                      child: _AgentRow(u, name: name(u)),
                    ),
                  ),
                ),
              const SizedBox(height: 4),
            ],
          ),
        );
        final full = detail == null
            ? null
            : card(
                _Detail(
                  detail,
                  name: name(detail),
                  chart: widget.conn.hasUsageHistory
                      ? UsageChart(
                          key: ValueKey(detail.key),
                          usage: detail,
                          fetch: () => widget.conn.usageHistory(detail.agent, detail.account?.id),
                        )
                      : null,
                ),
                width: 300,
              );
        if (narrow) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (full != null) ...[full, const SizedBox(height: 6)],
              list,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            list,
            if (full != null) ...[const SizedBox(width: 6), full],
          ],
        );
      },
    );
  }
}

/// A plan as it is shown: "Max".
String planLabel(String? plan) => plan == null || plan.isEmpty ? '' : plan[0].toUpperCase() + plan.substring(1);

/// When the soonest limit resets.
DateTime? _soonest(AgentUsage u) {
  final times = [for (final w in u.windows) ?w.resetsAt]..sort();
  return times.firstOrNull;
}

class _AgentRow extends StatelessWidget {
  const _AgentRow(this.u, {required this.name});
  final AgentUsage u;
  final String name;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final reset = _soonest(u);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 1), child: AgentIcon(u.agent, size: 18)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: name,
                      style: const TextStyle(fontWeight: FontWeight.w500),
                    ),
                    if (planLabel(u.plan).isNotEmpty)
                      TextSpan(
                        text: ' · ${planLabel(u.plan)}',
                        style: TextStyle(color: p.muted),
                      ),
                    if (reset != null)
                      TextSpan(
                        text: '   ${untilLabel(reset)} 후 초기화',
                        style: TextStyle(fontSize: 11, color: p.muted),
                      ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 5),
              Wrap(
                spacing: 10,
                runSpacing: 4,
                children: [
                  for (final w in u.windows)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // A long group name (Antigravity's models) ends in
                        // "…" at the line's width; the bar and percent stay.
                        Flexible(
                          child: Tooltip(
                            message: limitLabel(w),
                            waitDuration: rowTooltipWait,
                            child: Text(
                              limitLabel(w),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: p.muted),
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                        _Bar(w.usedPercent, width: 36),
                        const SizedBox(width: 5),
                        Text('${w.usedPercent.round()}%', style: const TextStyle(fontSize: 11.5)),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
        Icon(Icons.chevron_right, size: 16, color: p.muted),
      ],
    );
  }
}

/// One agent's limits in full: each with its bar, percent and reset.
class _Detail extends StatelessWidget {
  const _Detail(this.u, {required this.name, this.chart});
  final AgentUsage u;
  final String name;

  /// The usage over time, under the last bar.
  final Widget? chart;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              AgentIcon(u.agent, size: 16),
              const SizedBox(width: 8),
              Expanded(
                child: Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
              if (u.updatedAt != null)
                Text(
                  DateTime.now().difference(u.updatedAt!).inMinutes < 1
                      ? '방금 업데이트됨'
                      : '${relativeTimeShort(u.updatedAt!)} 전',
                  style: TextStyle(fontSize: 11, color: p.muted),
                ),
            ],
          ),
          const SizedBox(height: 12),
          for (final w in u.windows) ...[
            Row(
              children: [
                // The label and when it resets in one line, cut at its end
                // when the label is long; the percent stays at the edge.
                Expanded(
                  child: Tooltip(
                    message: limitLabel(w),
                    waitDuration: rowTooltipWait,
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: limitLabel(w),
                            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                          ),
                          if (w.resetsAt != null)
                            TextSpan(
                              text: ' · ${untilLabel(w.resetsAt!)} 후 초기화',
                              style: TextStyle(fontSize: 12, color: p.muted),
                            ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                Text('${w.usedPercent.round()}%', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 6),
            _Bar(w.usedPercent, height: 6),
            const SizedBox(height: 12),
          ],
          ?chart,
        ],
      ),
    );
  }
}

/// "3분", "2시간": how long ago, for an update.
String relativeTimeShort(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inHours > 0) return '${d.inHours}시간';
  return '${d.inMinutes}분';
}

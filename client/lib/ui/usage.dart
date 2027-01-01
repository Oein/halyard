// The agents' subscription usage, at the foot of the sidebar.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/accounts.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/usage_rows.dart';
import 'agent_icon.dart';
import 'layered_bar.dart';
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

/// How far [w]'s window has run by [now], 0 to 1; null if that is not known,
/// or the reset has passed and the figures are the old window's.
double? windowElapsed(UsageWindow w, {DateTime? now}) {
  final reset = w.resetsAt;
  if (reset == null || w.minutes <= 0) return null;
  final left = reset.difference(now ?? DateTime.now());
  if (left <= Duration.zero) return null;
  return (1 - left.inSeconds / (w.minutes * 60)).clamp(0.0, 1.0);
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

class _Bar extends StatelessWidget {
  const _Bar(this.used, {this.width, this.height = 4, this.elapsed});
  final double used;

  /// Where to draw a line for the time gone by, 0 to 1 along the bar.
  final double? elapsed;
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
        color: barColor(p, used),
      ),
    );
    final at = elapsed;
    final marked = at == null
        ? bar
        : Stack(
            clipBehavior: Clip.none,
            children: [
              bar,
              // A little taller than the bar, so it shows on the fill too.
              Positioned(
                left: 0,
                right: 0,
                top: -2,
                bottom: -2,
                child: Align(
                  alignment: Alignment(at * 2 - 1, 0),
                  child: Container(
                    key: const ValueKey('usage-elapsed'),
                    width: 2,
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          );
    return width == null ? marked : SizedBox(width: width, child: marked);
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
  /// Rows in the line at most: more would not fit the sidebar.
  static const _lineMax = 3;

  /// The rows of the line; none when the session's own is left out, as the
  /// others' would pass for it.
  List<AgentUsage> _shown(List<AgentUsage> all, List<AgentUsage> rows) {
    final account = widget.account ?? ClaudeAccount.main;
    bool other(AgentUsage u) => u.account != null && u.account!.id != account;
    // Still on an account turned off, which has no row.
    if (widget.agent == 'claude' && (widget.conn.accounts.byId(account)?.disabled ?? false)) return const [];
    if (widget.agent != null && widget.conn.agentHidden(widget.agent!)) return const [];
    final theirs = all.where((u) => u.agent == (widget.agent ?? '') && !other(u)).toList();
    if (theirs.isNotEmpty && theirs.every(widget.conn.usageHidden)) return const [];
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
  Widget build(BuildContext context) => ListenableBuilder(listenable: widget.conn, builder: _line);

  Widget _line(BuildContext context, Widget? _) {
    final p = Palette.of(context);
    final rows = widget.conn.shownUsage();
    if (rows.isEmpty) return const SizedBox.shrink();
    final shown = _shown(widget.conn.usageCandidates(), rows);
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
                  if (shown.isEmpty)
                    // The session's own is left out: a way into the rest.
                    Flexible(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.data_usage, size: 12, color: p.muted),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              '사용량',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: p.muted),
                            ),
                          ),
                        ],
                      ),
                    ),
                  for (final (i, u) in shown.take(_lineMax).indexed) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Flexible(child: _CompactAgent(u)),
                  ],
                  if (shown.length > _lineMax)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: Text('+${shown.length - _lineMax}', style: TextStyle(fontSize: 11, color: p.muted)),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One agent in the footer's line: icon, a bar, percents. Two limits (5h and
/// a week) share one layered bar and each percent has its fill's colour in a
/// dot; otherwise the bar is of the fullest limit.
class _CompactAgent extends StatelessWidget {
  const _CompactAgent(this.u);
  final AgentUsage u;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final pair = limitPair(u.windows);
    final colors = pair == null ? null : layeredColors(p, pair.short, pair.long);
    final top = u.windows.isEmpty ? null : u.windows.map((w) => w.usedPercent).reduce((a, b) => a > b ? a : b);
    final style = TextStyle(fontSize: 11, color: p.muted, fontFeatures: const [FontFeature.tabularFigures()]);
    TextSpan percent(UsageWindow w, Color dot) => TextSpan(
      children: [
        TextSpan(text: '● ', style: TextStyle(color: dot, fontSize: 8)),
        TextSpan(
          text: '${w.usedPercent.round()}%',
          style: TextStyle(color: percentColor(p, w.usedPercent)),
        ),
      ],
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AgentIcon(u.agent, size: 12, badge: u.account?.badge, badgeLabel: u.account?.name),
        const SizedBox(width: 5),
        if (pair != null) ...[
          LayeredBar(short: pair.short, long: pair.long, width: 34),
          const SizedBox(width: 5),
        ] else if (top != null) ...[
          _Bar(top, width: 22, height: 3),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text.rich(
            pair != null
                ? TextSpan(
                    children: [
                      percent(pair.short, colors!.short),
                      const TextSpan(text: ' · '),
                      percent(pair.long, colors.long),
                    ],
                  )
                : TextSpan(
                    text: top == null ? u.note ?? '' : u.windows.map((w) => '${w.usedPercent.round()}%').join(' · '),
                  ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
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

  // After a refresh the spinner goes on until new figures arrive, or for
  // [_settle]: the server fetches them on its own time.
  static const _settleAfter = Duration(seconds: 12);
  Timer? _settle;
  bool _waiting = false;
  String _before = '';

  /// When the figures were last updated, to see new ones come.
  String _stamp() => [for (final u in widget.conn.usageCandidates()) '${u.key} ${u.updatedAt} ${u.error}'].join(',');

  @override
  void initState() {
    super.initState();
    widget.conn.addListener(_changed);
    // Figures are fetched on the server as they get old; asking is enough.
    unawaited(widget.conn.fetchUsage());
  }

  @override
  void dispose() {
    widget.conn.removeListener(_changed);
    _settle?.cancel();
    super.dispose();
  }

  void _changed() {
    if (_waiting && _stamp() != _before) _done();
  }

  void _done() {
    _settle?.cancel();
    _waiting = false;
    if (mounted && _refreshing) setState(() => _refreshing = false);
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    _settle?.cancel();
    _settle = Timer(_settleAfter, _done);
    try {
      await widget.conn.refreshUsage();
      _before = _stamp();
      _waiting = true;
    } catch (_) {
      // an sailboat without it; the list stays
      _done();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: widget.conn,
      builder: (context, _) {
        final rows = widget.conn.shownUsage();
        String name(AgentUsage u) => usageName(widget.conn, u);
        final detail = rows.where((u) => u.key == _detail).firstOrNull;
        // Beside each other where they fit; on a phone stacked, the agent in
        // full above the list, both as wide as the screen allows.
        final room = MediaQuery.sizeOf(context).width - 12;
        final narrow = room < 320 + 6 + 300;
        // Many rows scroll instead of running off a small window.
        final height = math.max(160.0, MediaQuery.sizeOf(context).height - 120);
        Widget card(Widget child, {double width = 320, double? maxHeight}) => Material(
          color: p.panel,
          elevation: 10,
          shadowColor: Colors.black54,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: p.border),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight ?? height),
            child: SizedBox(width: narrow ? math.min(room, 360) : width, child: child),
          ),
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
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (rows.isEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                          child: Text('보여 줄 사용량이 없습니다', style: TextStyle(fontSize: 12, color: p.muted)),
                        ),
                      for (final u in rows)
                        MouseRegion(
                          onEnter: (_) => setState(() => _detail = u.key),
                          // The hovered row is the one shown in full: its
                          // select fill is the hover.
                          child: Material(
                            color: _detail == u.key ? p.select : Colors.transparent,
                            child: InkWell(
                              hoverColor: Colors.transparent,
                              onTap: () => setState(() => _detail = _detail == u.key ? null : u.key),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(14, 9, 8, 9),
                                child: _AgentRow(u, name: name(u)),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 4),
            ],
          ),
          // Stacked, the same cap with one opened or not: the list stays put.
          maxHeight: narrow ? height * 0.6 : null,
        );
        final full = detail == null
            ? null
            : card(
                SingleChildScrollView(
                  child: _Detail(
                    detail,
                    name: name(detail),
                    chart: widget.conn.hasUsageHistory
                        ? UsageChart(
                            key: ValueKey(widget.conn.usageId(detail)),
                            usage: detail,
                            fetch: () => widget.conn.usageHistory(detail.agent, widget.conn.usageAccount(detail)),
                          )
                        : null,
                  ),
                ),
                width: 300,
              );
        if (narrow) {
          // The one opened takes what the list leaves.
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: height),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (full != null) ...[Flexible(child: full), const SizedBox(height: 6)],
                list,
              ],
            ),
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

/// What a row is called: its agent, and its account where there are several.
String usageName(ServerConn conn, AgentUsage u) =>
    [conn.agentById(u.agent)?.name ?? u.agent, ?u.account?.name].join(' · ');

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
    // With several accounts the name is what tells them apart: it keeps its
    // line, and the reset goes below it.
    final resetText = reset == null ? null : '${untilLabel(reset)} 후 초기화';
    final apart = u.account != null;
    Widget line = Text.rich(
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
          if (resetText != null && !apart)
            TextSpan(
              text: '   $resetText',
              style: TextStyle(fontSize: 11, color: p.muted),
            ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 13),
    );
    if (apart) line = Tooltip(message: name, waitDuration: rowTooltipWait, child: line);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 1), child: AgentIcon(u.agent, size: 18, badge: u.account?.badge, badgeLabel: u.account?.name)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              line,
              if (apart && resetText != null)
                Text(resetText, style: TextStyle(fontSize: 11, color: p.muted)),
              if (u.windows.isEmpty && u.note != null)
                // Why there are no figures; the raw reason is in the tooltip.
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Tooltip(
                    message: u.error ?? u.note!,
                    waitDuration: rowTooltipWait,
                    child: Text(
                      u.note!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.muted),
                    ),
                  ),
                ),
              if (u.windows.isNotEmpty) const SizedBox(height: 5),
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
              AgentIcon(u.agent, size: 16, badge: u.account?.badge, badgeLabel: u.account?.name),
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
          if (u.windows.isEmpty && u.note != null) ...[
            Text(u.note!, style: TextStyle(fontSize: 12.5, color: p.muted)),
            const SizedBox(height: 12),
          ],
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
            _Bar(w.usedPercent, height: 6, elapsed: windowElapsed(w)),
            const SizedBox(height: 12),
          ],
          // Why the last fetch failed, as the server said.
          if (u.error != null && u.error!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: SelectableText(u.error!, style: TextStyle(fontSize: 11, color: p.muted)),
            ),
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

/// In the settings: which accounts and agents the usage view shows on this
/// device. The ones left out stay usable; only their figures are not shown.
class UsageSettings extends StatelessWidget {
  const UsageSettings({super.key, required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: conn,
      builder: (context, _) {
        final rows = conn.usageCandidates();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(padding: EdgeInsets.fromLTRB(4, 20, 4, 8), child: SectionLabel('사용량 보기')),
            if (rows.isEmpty)
              Text('보여 줄 사용량이 아직 없습니다.', style: TextStyle(fontSize: 12, color: p.muted))
            else
              Material(
                color: p.panel,
                shape: RoundedRectangleBorder(
                  side: BorderSide(color: p.border),
                  borderRadius: BorderRadius.circular(10),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    for (final u in rows)
                      SwitchListTile(
                        secondary: AgentIcon(u.agent, size: 18, badge: u.account?.badge, badgeLabel: u.account?.name),
                        title: Text(usageName(conn, u), maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: switch ([planLabel(u.plan), ?u.note].where((t) => t.isNotEmpty).join(' · ')) {
                          '' => null,
                          final t => Text(t),
                        },
                        value: !conn.usageHidden(u),
                        onChanged: (on) => conn.setUsageHidden(conn.usageId(u), !on),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                '끈 계정도 그대로 쓸 수 있습니다. 사이드바와 사용량 창에서만 숨깁니다. 이 기기에만 적용됩니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
            if (conn.info?.claudeUsageAuto case final auto?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Material(
                  color: p.panel,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: p.border),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SwitchListTile(
                    title: const Text('Claude 사용량 자동 조회'),
                    subtitle: const Text(
                      '서버가 계정마다 주기적으로 claude의 /usage를 실행해 사용량을 가져옵니다. 끄면 사용량 창에서 새로 고침을 '
                      '누를 때만 가져오고, 실행 중인 세션이 알려 주는 값은 계속 받습니다. 이 서버의 모든 기기에 적용됩니다.',
                    ),
                    value: auto,
                    onChanged: conn.connected ? (on) => guard(context, () => conn.setClaudeUsageAuto(on)) : null,
                  ),
                ),
              ),
            if (conn.hasUsageHistory)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Material(
                  color: p.panel,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: p.border),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: const UsageGraphSwitch(),
                ),
              ),
          ],
        );
      },
    );
  }
}

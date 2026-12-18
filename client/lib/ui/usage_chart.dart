// An agent's usage over time, under its limits in the usage card.
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import 'theme.dart';
import 'usage.dart' show windowLabel;
import 'widgets.dart';

/// The switch for the graph in the settings (a device preference).
class UsageGraphSwitch extends StatelessWidget {
  const UsageGraphSwitch({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return SwitchListTile(
      title: const Text('사용량 그래프'),
      subtitle: const Text('사용량 자세히 보기 아래에 시간에 따른 사용량을 그래프로 보여 줍니다. 꺼도 서버는 기록을 계속 쌓습니다.'),
      value: app.usageGraph,
      onChanged: app.setUsageGraph,
    );
  }
}

/// How far back the graph shows.
enum ChartSpan {
  day('24시간', Duration(hours: 24)),
  week('7일', Duration(days: 7)),
  month('30일', Duration(days: 30));

  const ChartSpan(this.label, this.length);
  final String label;
  final Duration length;
}

/// Where nothing was measured for this long, the line breaks.
const chartGap = Duration(hours: 2);

/// A series' points as lines to draw: broken where nothing was measured
/// for over [gap], and a reset (a drop) straight down at its time, not
/// sloping from the point before.
List<List<UsagePoint>> chartSegments(List<UsagePoint> points, {Duration gap = chartGap}) {
  final out = <List<UsagePoint>>[];
  UsagePoint? prev;
  for (final p in points) {
    if (prev == null || p.t.difference(prev.t) > gap) {
      out.add([p]);
    } else {
      final seg = out.last;
      if (p.p < prev.p) seg.add(UsagePoint(p.t, prev.p));
      seg.add(p);
    }
    prev = p;
  }
  return out;
}

/// The percent at [t]: the last point before it, unless that is too old.
double? chartValueAt(List<UsagePoint> points, DateTime t, {Duration gap = chartGap}) {
  UsagePoint? at;
  for (final p in points) {
    if (p.t.isAfter(t)) break;
    at = p;
  }
  return at == null || t.difference(at.t) > gap ? null : at.p;
}

/// One colour per window, in order: told apart also with a colour vision
/// deficiency, on the card in either theme. Keep the order.
List<Color> chartColors(Brightness b) => b == Brightness.dark
    ? const [
        Color(0xFF338CED),
        Color(0xFFE76624),
        Color(0xFF00A888),
        Color(0xFFD28E05),
        Color(0xFFE24D8B),
        Color(0xFF0AAC23),
      ]
    : const [
        Color(0xFF257DE0),
        Color(0xFFF47230),
        Color(0xFF00B894),
        Color(0xFFF2A600),
        Color(0xFFEE7FAC),
        Color(0xFF008A17),
      ];

String _seriesName(UsageSeries s) => s.label.isEmpty ? windowLabel(s.minutes) : '${s.label} ${windowLabel(s.minutes)}';

String _two(int n) => n.toString().padLeft(2, '0');

String _at(DateTime t) => '${t.month}/${t.day} ${_two(t.hour)}:${_two(t.minute)}';

/// The graph: a line per window over the span chosen, 0 to 100 %.
class UsageChart extends StatefulWidget {
  const UsageChart({super.key, required this.usage, required this.fetch});
  final AgentUsage usage;

  /// Asks the server for the history.
  final Future<List<UsageSeries>> Function() fetch;

  @override
  State<UsageChart> createState() => _UsageChartState();
}

class _UsageChartState extends State<UsageChart> {
  List<UsageSeries>? _series;
  bool _failed = false;
  bool _asked = false; // a request was sent (for this graph being on)
  ChartSpan _span = ChartSpan.day;
  DateTime? _hover;
  int _turn = 0; // answers of older requests are dropped

  Future<void> _load() async {
    final turn = ++_turn;
    try {
      final s = await widget.fetch();
      if (!mounted || turn != _turn) return;
      setState(() {
        _series = s;
        _failed = false;
      });
    } catch (_) {
      if (!mounted || turn != _turn) return;
      // What was shown stays when only a refresh fails.
      if (_series == null) setState(() => _failed = true);
    }
  }

  @override
  void didUpdateWidget(UsageChart old) {
    super.didUpdateWidget(old);
    if (_asked && old.usage.updatedAt != widget.usage.updatedAt) unawaited(_load());
  }

  @override
  void dispose() {
    _turn++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final on = AppScope.maybeOf(context)?.usageGraph ?? true;
    if (!on) {
      _asked = false;
      return const SizedBox.shrink();
    }
    if (!_asked) {
      _asked = true;
      scheduleMicrotask(() {
        if (mounted) _load();
      });
    }
    final p = Palette.of(context);
    final short = MediaQuery.sizeOf(context).height < 560;
    final plotHeight = short ? 72.0 : 108.0;
    final colors = chartColors(Theme.of(context).brightness);
    final now = DateTime.now();
    final from = now.subtract(_span.length);
    final series = [
      for (final s in _series ?? const <UsageSeries>[])
        if (s.points.any((x) => !x.t.isBefore(from))) s,
    ];
    final enough = series.any((s) => s.points.where((x) => !x.t.isBefore(from)).length >= 2);

    Widget body;
    if (_series == null) {
      body = Center(
        child: _failed
            ? Text('그래프를 불러오지 못했습니다', style: TextStyle(fontSize: 11.5, color: p.muted))
            : const Spinner(size: 14),
      );
    } else if (!enough) {
      body = Center(
        child: Text(
          '기록이 쌓이면 여기에 그래프가 표시됩니다',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, color: p.muted),
        ),
      );
    } else {
      body = _Plot(
        series: series,
        colors: colors,
        from: from,
        to: now,
        span: _span,
        hover: _hover,
        onHover: (t) => setState(() => _hover = t),
      );
    }

    final hover = _hover;
    final readout = hover == null || !enough
        ? ''
        : '${_at(hover)}  ·  ${[for (final s in series)
            if (chartValueAt(s.points, hover) case final v?) '${_seriesName(s)} ${v.round()}%'].join('  ')}';

    return Semantics(
      container: true,
      label: _describe(series, enough),
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Divider(height: 1, color: p.border),
              const SizedBox(height: 10),
              Row(
                children: [
                  Text(
                    '시간별 사용량',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.text),
                  ),
                  const Spacer(),
                  for (final s in ChartSpan.values)
                    _SpanButton(
                      s.label,
                      selected: s == _span,
                      onTap: () => setState(() {
                        _span = s;
                        _hover = null;
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              // Always two lines, so the card does not move with the pointer.
              SizedBox(
                height: 28,
                child: Text(
                  readout.isEmpty ? ' ' : readout,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: p.muted, height: 1.3),
                ),
              ),
              SizedBox(height: plotHeight + 16, child: body),
              if (enough) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  children: [
                    for (final (i, s) in series.indexed)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 10,
                            height: 3,
                            decoration: BoxDecoration(
                              color: colors[i % colors.length],
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(_seriesName(s), style: TextStyle(fontSize: 11, color: p.muted)),
                        ],
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _describe(List<UsageSeries> series, bool enough) {
    if (_series == null) return _failed ? '사용량 그래프를 불러오지 못했습니다' : '사용량 그래프를 불러오는 중';
    if (!enough) return '사용량 그래프: 기록이 아직 부족합니다';
    final from = DateTime.now().subtract(_span.length);
    final parts = [
      for (final s in series)
        () {
          final pts = s.points.where((x) => !x.t.isBefore(from)).toList();
          final top = pts.fold<double>(0, (a, b) => b.p > a ? b.p : a);
          return '${_seriesName(s)} 지금 ${pts.last.p.round()}%, 최고 ${top.round()}%';
        }(),
    ];
    return '최근 ${_span.label}의 사용량 그래프. ${parts.join('. ')}';
  }
}

class _SpanButton extends StatelessWidget {
  const _SpanButton(this.label, {required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          decoration: BoxDecoration(color: selected ? p.select : null, borderRadius: BorderRadius.circular(6)),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? p.text : p.muted,
            ),
          ),
        ),
      ),
    );
  }
}

class _Plot extends StatelessWidget {
  const _Plot({
    required this.series,
    required this.colors,
    required this.from,
    required this.to,
    required this.span,
    required this.hover,
    required this.onHover,
  });
  final List<UsageSeries> series;
  final List<Color> colors;
  final DateTime from, to;
  final ChartSpan span;
  final DateTime? hover;
  final ValueChanged<DateTime?> onHover;

  static const left = 26.0;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return LayoutBuilder(
      builder: (context, c) {
        DateTime at(double dx) {
          final f = ((dx - left) / (c.maxWidth - left - 4)).clamp(0.0, 1.0);
          return from.add(Duration(microseconds: (to.difference(from).inMicroseconds * f).round()));
        }

        return MouseRegion(
          onHover: (e) => onHover(at(e.localPosition.dx)),
          onExit: (_) => onHover(null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.mouse},
            onTapDown: (d) => onHover(at(d.localPosition.dx)),
            onHorizontalDragUpdate: (d) => onHover(at(d.localPosition.dx)),
            onHorizontalDragEnd: (_) => onHover(null),
            child: CustomPaint(
              size: Size(c.maxWidth, c.maxHeight),
              painter: UsagePlotPainter(
                series: series,
                colors: colors,
                from: from,
                to: to,
                span: span,
                hover: hover,
                grid: p.border,
                label: p.muted,
                font: DefaultTextStyle.of(context).style,
                ring: p.panel,
                cursor: p.text.withValues(alpha: 0.35),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Draws the lines of [series] between [from] and [to].
class UsagePlotPainter extends CustomPainter {
  UsagePlotPainter({
    required this.series,
    required this.colors,
    required this.from,
    required this.to,
    required this.span,
    required this.hover,
    required this.grid,
    required this.label,
    required this.font,
    required this.ring,
    required this.cursor,
  });
  final List<UsageSeries> series;
  final List<Color> colors;
  final DateTime from, to;
  final ChartSpan span;
  final DateTime? hover;
  final Color grid, label, ring, cursor;
  final TextStyle font;

  void _text(Canvas canvas, String s, Offset at, {bool right = false, bool center = false}) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: font.copyWith(fontSize: 9.5, color: label),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final dx = right ? at.dx - tp.width : (center ? at.dx - tp.width / 2 : at.dx);
    tp.paint(canvas, Offset(dx, at.dy - tp.height / 2));
  }

  @override
  void paint(Canvas canvas, Size size) {
    const left = _Plot.left, right = 4.0, bottom = 16.0, top = 4.0;
    final w = size.width - left - right, h = size.height - bottom - top;
    final total = to.difference(from).inMicroseconds;
    double x(DateTime t) => left + w * (t.difference(from).inMicroseconds / total);
    double y(double v) => top + h * (1 - v / 100);

    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (final v in const [0, 50, 100]) {
      canvas.drawLine(Offset(left, y(v.toDouble())), Offset(left + w, y(v.toDouble())), gridPaint);
      _text(canvas, '$v', Offset(left - 5, y(v.toDouble())), right: true);
    }
    // Time ticks: the hour for a day, the date otherwise.
    for (var i = 0; i < 4; i++) {
      final t = from.add(Duration(microseconds: total * i ~/ 3));
      final s = span == ChartSpan.day ? '${_two(t.hour)}시' : '${t.month}/${t.day}';
      final px = x(t);
      _text(canvas, s, Offset(i == 0 ? px + 8 : (i == 3 ? px - 8 : px), size.height - 6), center: true);
    }

    canvas.save();
    canvas.clipRect(Rect.fromLTWH(left, 0, w + right, size.height - bottom + 2));
    for (final (i, s) in series.indexed) {
      final paint = Paint()
        ..color = colors[i % colors.length]
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      for (final seg in chartSegments(s.points)) {
        if (seg.length == 1) {
          canvas.drawCircle(Offset(x(seg.first.t), y(seg.first.p)), 1.6, Paint()..color = paint.color);
          continue;
        }
        final path = Path()..moveTo(x(seg.first.t), y(seg.first.p));
        for (final pt in seg.skip(1)) {
          path.lineTo(x(pt.t), y(pt.p));
        }
        canvas.drawPath(path, paint);
      }
    }
    canvas.restore();

    final hv = hover;
    if (hv != null) {
      final hx = x(hv);
      canvas.drawLine(Offset(hx, top), Offset(hx, top + h), Paint()..color = cursor);
      for (final (i, s) in series.indexed) {
        final v = chartValueAt(s.points, hv);
        if (v == null) continue;
        final c = Offset(hx, y(v));
        canvas.drawCircle(c, 4.5, Paint()..color = ring);
        canvas.drawCircle(c, 3, Paint()..color = colors[i % colors.length]);
      }
    }
  }

  @override
  bool shouldRepaint(UsagePlotPainter o) =>
      o.series != series ||
      o.font != font ||
      o.hover != hover ||
      o.span != span ||
      o.from != from ||
      o.colors != colors;
}

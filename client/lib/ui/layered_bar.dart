// A bar of two limits at once: the footer's line for an agent with a short
// window and a week.
import 'package:flutter/material.dart';

import '../core/models.dart';
import 'theme.dart';
import 'usage.dart';

/// The two limits a layered bar shows: the short window and the longer one,
/// out of [windows] without a name (the model-specific ones show only in the
/// panel). Null when they are not such a pair.
({UsageWindow short, UsageWindow long})? limitPair(List<UsageWindow> windows) {
  final plain = [
    for (final w in windows)
      if (w.label.isEmpty) w,
  ];
  if (plain.length != 2 || plain[0].minutes == plain[1].minutes) return null;
  plain.sort((a, b) => a.minutes.compareTo(b.minutes));
  return (short: plain[0], long: plain[1]);
}

/// A bar's colour by how much is used: amber from 70, red from 90.
Color barColor(Palette p, double used) => used >= 90
    ? p.red
    : used >= 70
    ? p.amber
    : p.accent;

/// How much of its colour the fill behind keeps.
const backFillAlpha = 0.35;

/// The colours of the two fills, one hue by the fuller one's use (two hues in
/// one bar clash): the one with less used is in front and solid, the other
/// faded.
({Color short, Color long}) layeredColors(Palette p, UsageWindow short, UsageWindow long) {
  final shortFront = short.usedPercent <= long.usedPercent;
  final solid = barColor(p, shortFront ? long.usedPercent : short.usedPercent);
  final faded = solid.withValues(alpha: backFillAlpha);
  return (short: shortFront ? solid : faded, long: shortFront ? faded : solid);
}

/// One track with both limits' fills from its left: the one with less used
/// in front, over the other at the same height.
class LayeredBar extends StatelessWidget {
  const LayeredBar({super.key, required this.short, required this.long, this.width = 36, this.height = 6});
  final UsageWindow short, long;
  final double width, height;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    double frac(UsageWindow w) => (w.usedPercent / 100).clamp(0.0, 1.0);
    final shortFront = short.usedPercent <= long.usedPercent;
    Widget fill(UsageWindow w, Color c) => Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      width: width * frac(w),
      child: DecoratedBox(
        decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(height)),
      ),
    );
    final colors = layeredColors(p, short, long);
    final s = fill(short, colors.short);
    final l = fill(long, colors.long);
    return Semantics(
      label: '${limitLabel(short)} ${short.usedPercent.round()}%, ${limitLabel(long)} ${long.usedPercent.round()}%',
      excludeSemantics: true,
      child: SizedBox(
        width: width,
        height: height,
        child: DecoratedBox(
          decoration: BoxDecoration(color: p.border, borderRadius: BorderRadius.circular(height)),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(height),
            child: Stack(children: shortFront ? [l, s] : [s, l]),
          ),
        ),
      ),
    );
  }
}

/// A percent's colour: muted, amber from 70, red from 90.
Color percentColor(Palette p, double used) => used >= 90
    ? p.red
    : used >= 70
    ? p.amber
    : p.muted;

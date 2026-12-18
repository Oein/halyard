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

/// The colour of a limit by which it is: the short window one hue, the
/// longer another, whichever has the more used. Not the warning colours.
Color shortLimitColor(Palette p) => p.accent;
Color longLimitColor(Palette p) => p.green;

/// One track with both limits' fills from its left: the one with less used
/// in front, a pixel inside the other, so both read even when close or equal.
class LayeredBar extends StatelessWidget {
  const LayeredBar({super.key, required this.short, required this.long, this.width = 36, this.height = 6});
  final UsageWindow short, long;
  final double width, height;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    double frac(UsageWindow w) => (w.usedPercent / 100).clamp(0.0, 1.0);
    final shortFront = short.usedPercent <= long.usedPercent;
    Widget fill(UsageWindow w, Color c, {required bool front}) => Positioned(
      left: front ? 1 : 0,
      top: front ? 1 : 0,
      bottom: front ? 1 : 0,
      width: front ? (width - 2) * frac(w) : width * frac(w),
      child: DecoratedBox(
        decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(height)),
      ),
    );
    final s = fill(short, shortLimitColor(p), front: shortFront);
    final l = fill(long, longLimitColor(p), front: !shortFront);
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

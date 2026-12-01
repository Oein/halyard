// Split panes: the session area divides into groups side by side or
// stacked, each with its own tabs, as in editors. Tabs move between groups
// by dragging, and dropping one on a group's edge splits it there.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'desktop_chrome.dart';
import 'theme.dart';

/// A group of tabs: one pane of the layout.
class PaneGroup {
  PaneGroup([List<String>? tabs, this.selected]) : tabs = tabs ?? [];
  final List<String> tabs;
  String? selected;
}

/// Groups side by side (horizontal) or stacked (vertical), sized by weight.
class PaneSplit {
  PaneSplit(this.axis, this.children, this.weights);
  final Axis axis;

  /// [PaneGroup]s and [PaneSplit]s.
  final List<Object> children;
  final List<double> weights;
}

enum SplitSide { left, right, up, down }

extension on SplitSide {
  Axis get axis => this == SplitSide.left || this == SplitSide.right ? Axis.horizontal : Axis.vertical;
  bool get after => this == SplitSide.right || this == SplitSide.down;
}

class PaneLayout {
  Object root = PaneGroup();
  late PaneGroup focused = root as PaneGroup;

  Iterable<PaneGroup> get groups sync* {
    Iterable<PaneGroup> walk(Object n) sync* {
      if (n is PaneGroup) {
        yield n;
      } else if (n is PaneSplit) {
        for (final c in n.children) {
          yield* walk(c);
        }
      }
    }

    yield* walk(root);
  }

  bool get isSplit => root is PaneSplit;

  /// Every open tab, group by group.
  List<String> get tabs => [for (final g in groups) ...g.tabs];

  /// The tab shown in each group.
  Set<String> get visible => {for (final g in groups) ?g.selected};

  PaneGroup? groupOf(String id) {
    for (final g in groups) {
      if (g.tabs.contains(id)) return g;
    }
    return null;
  }

  /// Shows [id]: where it is open already, else in the focused group.
  void open(String id) {
    final g = groupOf(id) ?? (focused..tabs.add(id));
    g.selected = id;
    focused = g;
  }

  void close(String id) {
    final g = groupOf(id);
    if (g == null) return;
    final i = g.tabs.indexOf(id);
    g.tabs.removeAt(i);
    if (g.selected == id) g.selected = g.tabs.isEmpty ? null : g.tabs[(i - 1).clamp(0, g.tabs.length - 1)];
    if (g.tabs.isEmpty) removeGroup(g);
  }

  void closeOthers(String id) {
    final g = groupOf(id);
    if (g == null) return;
    g.tabs.retainWhere((t) => t == id);
    g.selected = id;
  }

  /// Ctrl+Tab: the next tab, going on into the next group past the last
  /// tab of this one.
  void cycle(int step) {
    final all = [
      for (final g in groups)
        for (final t in g.tabs) (g, t),
    ];
    if (all.length < 2) return;
    // An empty focused group has no place in the order: start at its edge.
    final at = all.indexWhere((e) => e.$1 == focused && e.$2 == focused.selected);
    final (g, tab) = all[at < 0 ? (step > 0 ? 0 : all.length - 1) : (at + step) % all.length];
    g.selected = tab;
    focused = g;
  }

  /// The next group, in reading order.
  void focusNext(int step) {
    final all = groups.toList();
    if (all.length < 2) return;
    focused = all[(all.indexOf(focused) + step) % all.length];
  }

  /// Each group's size as last laid out (see [SplitPanes]).
  final _sizes = Expando<Size>();

  /// The least a pane may be across, or high, split or dragged.
  static const minPane = 260.0;

  /// Whether [target] has the room to split on [side]: both halves at
  /// least [minPane] across that way, given [extra] room it would gain (a
  /// panel beside the panes giving way). A group not laid out yet may split.
  bool canSplit(PaneGroup target, SplitSide side, {double extra = 0}) {
    final size = _sizes[target];
    if (size == null) return true;
    final extent = (side.axis == Axis.horizontal ? size.width : size.height) + extra;
    return (extent - 5) / 2 >= minPane; // 5: the divider between them
  }

  /// The most panes side by side anywhere in the layout.
  int get columns {
    int walk(Object n) => switch (n) {
      PaneSplit(axis: Axis.horizontal) => n.children.fold(0, (a, c) => a + walk(c)),
      PaneSplit() => n.children.fold(1, (a, c) => math.max(a, walk(c))),
      _ => 1,
    };
    return walk(root);
  }

  /// Splits [target], putting a new group on its [side]. With [move], that
  /// tab moves into the new group; without, the new group starts empty and
  /// takes the next session opened. Returns the new group, focused; null,
  /// and nothing changes, where there is no room for it ([canSplit], with
  /// [extra] room).
  PaneGroup? split(PaneGroup target, SplitSide side, {String? move, double extra = 0}) {
    if (!canSplit(target, side, extra: extra)) return null;
    final from = move == null ? null : groupOf(move);
    // Splitting a group off its only tab would leave it empty.
    if (from == target && target.tabs.length == 1) return null;
    final g = PaneGroup();
    final parent = _parentOf(target);
    if (parent != null && parent.axis == side.axis) {
      final i = parent.children.indexOf(target);
      final w = parent.weights[i] / 2;
      parent.weights[i] = w;
      final at = side.after ? i + 1 : i;
      parent.children.insert(at, g);
      parent.weights.insert(at, w);
    } else {
      final s = PaneSplit(side.axis, side.after ? [target, g] : [g, target], [1, 1]);
      _replace(target, s);
    }
    if (move != null && from != null) _move(move, from, g);
    focused = g;
    return g;
  }

  /// Moves tab [id] into group [to], before the tab now at [index], or
  /// to the end; within its own group, that reorders it.
  void move(String id, PaneGroup to, {int? index}) {
    final from = groupOf(id);
    if (from == null) return;
    if (from == to) {
      if (index == null) return;
      final i = to.tabs.indexOf(id);
      to.tabs.removeAt(i);
      // Taking it out shifts the tabs after it one place left.
      to.tabs.insert((index > i ? index - 1 : index).clamp(0, to.tabs.length), id);
      to.selected = id;
    } else {
      _move(id, from, to, index: index);
    }
    focused = to;
  }

  void _move(String id, PaneGroup from, PaneGroup to, {int? index}) {
    final i = from.tabs.indexOf(id);
    from.tabs.removeAt(i);
    if (from.selected == id) {
      from.selected = from.tabs.isEmpty ? null : from.tabs[(i - 1).clamp(0, from.tabs.length - 1)];
    }
    to.tabs.insert((index ?? to.tabs.length).clamp(0, to.tabs.length), id);
    to.selected = id;
    if (from.tabs.isEmpty) removeGroup(from);
  }

  /// Closes a group (its tabs go with it), unless it is the only one.
  void removeGroup(PaneGroup g) {
    final parent = _parentOf(g);
    if (parent == null) return;
    final i = parent.children.indexOf(g);
    final all = groups.toList();
    parent.children.removeAt(i);
    final w = parent.weights.removeAt(i);
    parent.weights[i > 0 ? i - 1 : 0] += w;
    if (parent.children.length == 1) _replace(parent, parent.children.single);
    if (focused == g) {
      final j = all.indexOf(g);
      final rest = groups.toList();
      focused = rest[(j - 1).clamp(0, rest.length - 1)];
    }
  }

  /// Drops tabs whose sessions are gone, and groups left empty by that.
  void retain(bool Function(String id) exists) {
    for (final g in groups.toList()) {
      final before = g.tabs.length;
      g.tabs.retainWhere(exists);
      if (g.selected != null && !g.tabs.contains(g.selected)) g.selected = g.tabs.lastOrNull;
      if (before > 0 && g.tabs.isEmpty) removeGroup(g);
    }
  }

  PaneSplit? _parentOf(Object node) {
    PaneSplit? walk(Object n) {
      if (n is! PaneSplit) return null;
      if (n.children.contains(node)) return n;
      for (final c in n.children) {
        final p = walk(c);
        if (p != null) return p;
      }
      return null;
    }

    return walk(root);
  }

  /// Puts [by] where [node] is. A split landing in a split of the same
  /// direction merges into it.
  void _replace(Object node, Object by) {
    final parent = _parentOf(node);
    if (parent == null) {
      root = by;
      return;
    }
    final i = parent.children.indexOf(node);
    if (by is PaneSplit && by.axis == parent.axis) {
      final w = parent.weights[i];
      final sum = by.weights.fold<double>(0, (a, b) => a + b);
      parent.children
        ..removeAt(i)
        ..insertAll(i, by.children);
      parent.weights
        ..removeAt(i)
        ..insertAll(i, by.weights.map((x) => x / sum * w));
    } else {
      parent.children[i] = by;
    }
  }
}

/// Lays out a [PaneLayout], each group drawn by [group].
class SplitPanes extends StatelessWidget {
  const SplitPanes({super.key, required this.layout, required this.group, required this.onChanged});
  final PaneLayout layout;
  final Widget Function(BuildContext context, PaneGroup g) group;

  /// A divider moved.
  final VoidCallback onChanged;

  static const _minPane = PaneLayout.minPane;

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, box) => _node(context, layout.root, Size(box.maxWidth, box.maxHeight)));

  /// Node [n], given [size] to fill. Each group's size is noted on the
  /// layout, which splits only groups with the room to halve.
  Widget _node(BuildContext context, Object n, Size size) {
    if (n is PaneGroup) {
      layout._sizes[n] = size;
      return KeyedSubtree(key: ObjectKey(n), child: group(context, n));
    }
    final s = n as PaneSplit;
    final horizontal = s.axis == Axis.horizontal;
    final total = (horizontal ? size.width : size.height) - 5 * (s.children.length - 1);
    final sum = s.weights.fold<double>(0, (a, b) => a + b);
    final children = <Widget>[];
    for (var i = 0; i < s.children.length; i++) {
      if (i > 0) {
        final k = i;
        children.add(
          PaneResizer(
            axis: horizontal ? Axis.horizontal : Axis.vertical,
            onDrag: (d) {
              // Moves weight between the panes on either side, keeping
              // both at a usable size.
              final dw = d / total * sum;
              final min = _minPane / total * sum;
              final a = s.weights[k - 1], b = s.weights[k];
              final na = (a + dw).clamp(min, a + b - min);
              if (a + b < 2 * min) return;
              s.weights[k - 1] = na;
              s.weights[k] = a + b - na;
              onChanged();
            },
            onEnd: () {},
            onReset: () {
              final avg = (s.weights[k - 1] + s.weights[k]) / 2;
              s.weights[k - 1] = avg;
              s.weights[k] = avg;
              onChanged();
            },
          ),
        );
      }
      final share = total * s.weights[i] / sum;
      children.add(
        Flexible(
          key: ObjectKey(s.children[i]),
          fit: FlexFit.tight,
          flex: (s.weights[i] / sum * 10000).round().clamp(1, 10000),
          child: _node(context, s.children[i], horizontal ? Size(share, size.height) : Size(size.width, share)),
        ),
      );
    }
    return Flex(direction: s.axis, crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}

/// Where a tab dragged over a pane lands: a side splits, the middle moves
/// it into the pane.
SplitSide? dropSide(Size size, Offset at) {
  final x = at.dx / size.width, y = at.dy / size.height;
  final edges = {SplitSide.left: x, SplitSide.right: 1 - x, SplitSide.up: y, SplitSide.down: 1 - y};
  final nearest = edges.entries.reduce((a, b) => a.value <= b.value ? a : b);
  return nearest.value < 0.25 ? nearest.key : null;
}

/// The highlight over a pane while a tab is dragged onto it.
class DropHint extends StatelessWidget {
  const DropHint(this.side, {super.key});
  final SplitSide? side;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final box = Container(
      margin: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: p.accent.withValues(alpha: 0.12),
        border: Border.all(color: p.accent, width: 1.5),
        borderRadius: BorderRadius.circular(8),
      ),
    );
    return IgnorePointer(
      child: switch (side) {
        null => box,
        SplitSide.left => Row(
          children: [
            Expanded(child: box),
            const Spacer(),
          ],
        ),
        SplitSide.right => Row(
          children: [
            const Spacer(),
            Expanded(child: box),
          ],
        ),
        SplitSide.up => Column(
          children: [
            Expanded(child: box),
            const Spacer(),
          ],
        ),
        SplitSide.down => Column(
          children: [
            const Spacer(),
            Expanded(child: box),
          ],
        ),
      },
    );
  }
}

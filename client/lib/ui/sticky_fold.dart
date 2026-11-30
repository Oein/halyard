// Opened blocks in the timeline (tool calls, pasted text, thinking, …) can
// run far past the screen. While one runs past the top of the timeline,
// its header stays pinned there with a button that folds it again.
import 'package:flutter/material.dart';

import 'theme.dart';
import 'timeline.dart' show timelineGutter;

/// An opened block, registered with the nearest [StickyFold].
class FoldEntry {
  FoldEntry({required this.header, required this.fold, this.inset = 0, this.card = false});

  /// Wraps the whole block, header and body, to measure it.
  final key = GlobalKey();
  final WidgetBuilder header;
  final VoidCallback fold;

  /// How far the block's header sits in from the conversation's column:
  /// a card's border and padding (11), nothing for an inline block.
  final double inset;

  /// A card's header bar, 32 tall; the pinned bar matches it.
  final bool card;
}

class _FoldScope extends InheritedWidget {
  const _FoldScope({required this.state, required super.child});
  final _StickyFoldState state;

  @override
  bool updateShouldNotify(_FoldScope old) => old.state != state;
}

/// Lets an opened block show its header pinned to the top of the
/// enclosing [StickyFold] while it is cut off there.
mixin Foldable<T extends StatefulWidget> on State<T> {
  FoldEntry? _entry;
  _StickyFoldState? _scope;

  /// The block's header, drawn again in the pinned bar.
  Widget foldHeader(BuildContext context);

  /// Closes the block.
  void fold();

  /// The block is a bordered card, its header a 32-tall bar.
  bool get foldCard => false;

  /// How far the header sits in from the block's left edge.
  double get foldInset => foldCard ? 11 : 0;

  /// Call from build with whether the block is open; returns the key to
  /// put on the whole block (null when nothing tracks it).
  Key? trackFold(bool open) {
    final scope = context.dependOnInheritedWidgetOfExactType<_FoldScope>()?.state;
    if (scope != _scope && _entry != null) {
      _scope?._remove(_entry!);
      _entry = null;
    }
    _scope = scope;
    if (scope == null) return null;
    if (open) {
      if (_entry == null) {
        _entry = FoldEntry(header: foldHeader, fold: fold, inset: foldInset, card: foldCard);
        scope._add(_entry!);
      }
    } else if (_entry != null) {
      scope._remove(_entry!);
      _entry = null;
    }
    return _entry?.key;
  }

  @override
  void dispose() {
    // Scrolled away (or gone): no longer a candidate.
    if (_entry != null) _scope?._remove(_entry!);
    super.dispose();
  }
}

class StickyFold extends StatefulWidget {
  const StickyFold({super.key, required this.child, this.padding = 24, this.gutter});
  final Widget child;

  /// The timeline's side padding, so the pinned header lines up.
  final double padding;

  /// The timeline's avatar column, which blocks sit to the right of;
  /// [timelineGutter] when not given.
  final double? gutter;

  @override
  State<StickyFold> createState() => _StickyFoldState();
}

class _StickyFoldState extends State<StickyFold> {
  final _open = <FoldEntry>{};
  FoldEntry? _pinned;
  bool _scheduled = false;

  void _add(FoldEntry e) {
    _open.add(e);
    _schedule();
  }

  void _remove(FoldEntry e) {
    if (_open.remove(e) && mounted) _schedule();
  }

  /// Measures after the frame being built is laid out.
  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      _update();
    });
  }

  /// Pins the innermost opened block whose header is above the top edge
  /// and whose body still shows below it.
  void _update() {
    if (!mounted) return;
    final me = context.findRenderObject() as RenderBox?;
    if (me == null || !me.attached) return;
    final top = me.localToGlobal(Offset.zero).dy;
    FoldEntry? pick;
    var pickTop = double.negativeInfinity;
    for (final e in _open) {
      final box = e.key.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) continue;
      final y = box.localToGlobal(Offset.zero).dy;
      final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
      if (y < top - 1 && bottom > top + 56 && y > pickTop) {
        pick = e;
        pickTop = y;
      }
    }
    if (pick != _pinned) setState(() => _pinned = pick);
  }

  void _foldPinned() {
    final e = _pinned;
    if (e == null) return;
    e.fold();
    setState(() => _pinned = null);
    // Bring the folded block's header back into view if it is still above.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = e.key.currentContext;
      if (ctx == null || !mounted) return;
      final me = context.findRenderObject() as RenderBox?;
      final box = ctx.findRenderObject() as RenderBox?;
      if (me == null || box == null || !box.attached) return;
      if (box.localToGlobal(Offset.zero).dy < me.localToGlobal(Offset.zero).dy) {
        Scrollable.ensureVisible(ctx, alignment: 0.1, duration: const Duration(milliseconds: 150));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final pinned = _pinned;
    return _FoldScope(
      state: this,
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _update();
          return false;
        },
        child: NotificationListener<ScrollNotification>(
          onNotification: (_) {
            _update();
            return false;
          },
          child: Stack(
            children: [
              widget.child,
              if (pinned != null)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Material(
                    color: p.panel,
                    elevation: 2,
                    shadowColor: Colors.black54,
                    child: InkWell(
                      onTap: _foldPinned,
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border(bottom: BorderSide(color: p.border)),
                        ),
                        height: pinned.card ? 32 : null,
                        padding: EdgeInsets.symmetric(horizontal: widget.padding, vertical: pinned.card ? 0 : 4),
                        alignment: Alignment.center,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 860),
                          child: Padding(
                            padding: EdgeInsets.only(
                              left: (widget.gutter ?? timelineGutter(context)) + pinned.inset,
                              right: pinned.inset,
                            ),
                            child: Row(
                              children: [
                                Expanded(child: IgnorePointer(child: pinned.header(context))),
                                const SizedBox(width: 8),
                                Icon(Icons.keyboard_arrow_up, size: 15, color: p.muted),
                                const SizedBox(width: 3),
                                Text('접기', style: TextStyle(fontSize: 11.5, color: p.muted)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

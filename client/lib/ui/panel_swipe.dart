import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// What a swipe does to the panels at either side of the window.
enum PanelSwipeKind { openLeft, closeLeft, openRight, closeRight }

/// Touch-only horizontal swipes over [child] that open and close the
/// panels at its sides: from an edge to bring a hidden panel in, across a
/// shown one to put it away. A mouse or a trackpad never swipes: it has
/// the buttons and the panels' edges.
///
/// [zoneAt] says which swipe a touch starting at a point (in [child]'s box)
/// could be; anywhere else the touch is left alone, so a scroll or a drag
/// in the panes never meets this. A horizontal scroll or drag inside a
/// zone still wins over the swipe, being nearer the finger.
class PanelSwipe extends StatefulWidget {
  const PanelSwipe({super.key, required this.zoneAt, required this.onSwipe, required this.child});

  final PanelSwipeKind? Function(Offset local, Size size) zoneAt;
  final ValueChanged<PanelSwipeKind> onSwipe;
  final Widget child;

  /// The pointers that swipe.
  static const devices = {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus};

  /// How far a slow swipe must go, and how fast a short one.
  static const distance = 48.0, speed = 400.0;

  @override
  State<PanelSwipe> createState() => _PanelSwipeState();
}

class _PanelSwipeState extends State<PanelSwipe> {
  PanelSwipeKind? _kind;
  double _dx = 0;

  PanelSwipeKind? _zone(Offset global) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return widget.zoneAt(box.globalToLocal(global), box.size);
  }

  void _end(DragEndDetails d) {
    final kind = _kind;
    _kind = null;
    if (kind == null) return;
    // Rightwards opens the left panel and closes the right one.
    final sign = kind == PanelSwipeKind.openLeft || kind == PanelSwipeKind.closeRight ? 1.0 : -1.0;
    final moved = sign * _dx, speed = sign * (d.primaryVelocity ?? 0);
    // Far enough without being flung back, or flung the right way.
    if ((moved >= PanelSwipe.distance && speed > -PanelSwipe.speed / 4) || speed >= PanelSwipe.speed) {
      widget.onSwipe(kind);
    }
  }

  @override
  Widget build(BuildContext context) {
    return RawGestureDetector(
      // Hit even where the panels leave gaps, under them as over them.
      behavior: HitTestBehavior.translucent,
      gestures: {
        _ZoneDrag: GestureRecognizerFactoryWithHandlers<_ZoneDrag>(
          () => _ZoneDrag(supportedDevices: PanelSwipe.devices),
          (r) => r
            ..dragStartBehavior = DragStartBehavior.down
            ..allow = ((e) => _zone(e.position) != null)
            ..onStart = (d) {
              _kind = _zone(d.globalPosition);
              _dx = 0;
            }
            ..onUpdate = (d) {
              _dx += d.primaryDelta ?? 0;
            }
            ..onEnd = _end
            ..onCancel = () {
              _kind = null;
            },
        ),
      },
      child: widget.child,
    );
  }
}

/// A horizontal drag that takes part only for touches in a zone.
class _ZoneDrag extends HorizontalDragGestureRecognizer {
  _ZoneDrag({super.supportedDevices});

  bool Function(PointerEvent event)? allow;

  @override
  bool isPointerAllowed(PointerEvent event) => super.isPointerAllowed(event) && (allow?.call(event) ?? false);
}

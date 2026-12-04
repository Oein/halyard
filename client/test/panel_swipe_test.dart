import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/panel_swipe.dart';

/// A touch dragging [dx] in 20 steps over 400ms: too slow to fling.
Future<void> slowDrag(WidgetTester tester, Offset from, double dx) async {
  final g = await tester.startGesture(from, kind: PointerDeviceKind.touch);
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await g.moveBy(Offset(dx / 20, 0));
  }
  await tester.pump(const Duration(milliseconds: 20));
  await g.up();
}

void main() {
  late List<PanelSwipeKind> swipes;

  Future<void> pump(WidgetTester tester, {Widget? inside}) async {
    swipes = [];
    await tester.pumpWidget(
      MaterialApp(
        home: PanelSwipe(
          // Left 100px: the sidebar; right 20px: the hidden inspector's edge.
          zoneAt: (at, size) => at.dx < 100
              ? PanelSwipeKind.closeLeft
              : at.dx > size.width - 20
              ? PanelSwipeKind.openRight
              : null,
          onSwipe: swipes.add,
          child: inside ?? const SizedBox.expand(),
        ),
      ),
    );
  }

  testWidgets('a touch swipe across a zone does its swipe', (tester) async {
    await pump(tester);
    await tester.dragFrom(const Offset(80, 300), const Offset(-70, 0), kind: PointerDeviceKind.touch);
    await tester.pumpAndSettle();
    final w = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    await tester.dragFrom(Offset(w - 5, 300), const Offset(-70, 0), kind: PointerDeviceKind.touch);
    await tester.pumpAndSettle();
    expect(swipes, [PanelSwipeKind.closeLeft, PanelSwipeKind.openRight]);
  });

  testWidgets('the wrong way, too short, or outside a zone does nothing', (tester) async {
    await pump(tester);
    await slowDrag(tester, const Offset(80, 300), 60);
    await slowDrag(tester, const Offset(80, 300), -30);
    await tester.dragFrom(const Offset(300, 300), const Offset(-100, 0), kind: PointerDeviceKind.touch);
    await tester.pumpAndSettle();
    expect(swipes, isEmpty);
  });

  testWidgets('a mouse never swipes', (tester) async {
    await pump(tester);
    await tester.dragFrom(const Offset(80, 300), const Offset(-70, 0), kind: PointerDeviceKind.mouse);
    await tester.dragFrom(const Offset(80, 300), const Offset(-70, 0), kind: PointerDeviceKind.trackpad);
    await tester.pumpAndSettle();
    expect(swipes, isEmpty);
  });

  testWidgets('a horizontal scroll in a zone wins over the swipe', (tester) async {
    await pump(
      tester,
      inside: ListView(
        scrollDirection: Axis.horizontal,
        children: [for (var i = 0; i < 20; i++) const SizedBox(width: 100)],
      ),
    );
    await tester.dragFrom(const Offset(80, 300), const Offset(-70, 0), kind: PointerDeviceKind.touch);
    await tester.pumpAndSettle();
    expect(swipes, isEmpty);
  });
}

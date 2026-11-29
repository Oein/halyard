import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  testWidgets('a clickable row shows it on hover: a chevron and what a click does', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              child: HoverTile(onTap: () => taps++, tooltip: '눌러서 열기', child: const Text('row')),
            ),
          ),
        ),
      ),
    );
    AnimatedOpacity chevron() => tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity));
    expect(chevron().opacity, 0);
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: tester.getCenter(find.text('row')));
    await tester.pump();
    expect(chevron().opacity, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('눌러서 열기'), findsOneWidget);
    await g.removePointer();
    await tester.tap(find.text('row'));
    expect(taps, 1);
    await tester.pump(const Duration(seconds: 2));
  });
}

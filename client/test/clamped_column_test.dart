import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  Widget app(int n, {String id = 'a', int visible = 3}) => MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: ClampedColumn(id: id, visible: visible, children: [for (var i = 0; i < n; i++) Text('row $i')]),
      ),
    ),
  );

  testWidgets('a long list shows its first rows, fades the last, opens and closes', (tester) async {
    await tester.pumpWidget(app(10));
    expect(find.text('row 3'), findsOneWidget);
    expect(find.text('row 4'), findsNothing);
    expect(
      find.descendant(of: find.byType(ShaderMask), matching: find.text('row 3')),
      findsOneWidget,
      reason: 'the row after them fades',
    );
    await tester.tap(find.text('7개 더 보기'));
    await tester.pumpAndSettle();
    expect(find.text('row 9'), findsOneWidget);
    expect(find.byType(ShaderMask), findsNothing);
    await tester.tap(find.text('접기'));
    await tester.pumpAndSettle();
    expect(find.text('row 4'), findsNothing);
    expect(find.text('7개 더 보기'), findsOneWidget);
  });

  testWidgets('a list one row over shows as it is', (tester) async {
    await tester.pumpWidget(app(4, id: 'b'));
    expect(find.text('row 3'), findsOneWidget);
    expect(find.byType(ShaderMask), findsNothing);
    expect(find.textContaining('더 보기'), findsNothing);
  });

  testWidgets('the button lights up on hover', (tester) async {
    await tester.pumpWidget(app(10, id: 'c'));
    final before = tester.widget<Text>(find.text('7개 더 보기')).style!.color;
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: tester.getCenter(find.text('7개 더 보기')));
    await tester.pump();
    expect(tester.widget<Text>(find.text('7개 더 보기')).style!.color, isNot(before));
    await g.removePointer();
  });

  testWidgets('with nothing running only the first row shows, fading', (tester) async {
    await tester.pumpWidget(app(10, id: 'd', visible: 0));
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('row 0')), findsOneWidget);
    expect(find.text('row 1'), findsNothing);
    expect(find.text('10개 더 보기'), findsOneWidget);
  });

  testWidgets('the fold button stays inset and follows the footer without jumping', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 400);
    addTearDown(tester.view.reset);
    final scroll = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            controller: scroll,
            child: Column(
              children: [
                const SizedBox(height: 100),
                ClampedColumn(
                  id: 'float',
                  visible: 3,
                  children: [for (var i = 0; i < 30; i++) SizedBox(height: 40, child: Text('row $i'))],
                ),
                const SizedBox(height: 150),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('27개 더 보기'));
    await tester.pumpAndSettle();
    final fold = find.text('접기');
    expect(fold, findsOneWidget);
    final pinned = tester.getCenter(fold).dy;
    expect(pinned, inInclusiveRange(350, 375));
    final end = scroll.position.maxScrollExtent;
    for (final offset in [100.0, 600.0, end - 150, end - 138]) {
      scroll.jumpTo(offset);
      await tester.pump();
      expect(fold, findsOneWidget);
      expect(tester.getCenter(fold).dy, closeTo(pinned, 1));
      expect(fold.hitTestable(), findsOneWidget);
    }
    var last = pinned;
    for (final offset in [end - 130, end - 122, end - 114, end - 106]) {
      scroll.jumpTo(offset);
      await tester.pump();
      final y = tester.getCenter(fold).dy;
      expect(y, inInclusiveRange(last - 8.01, last));
      last = y;
    }
    expect(last, lessThan(pinned));
    scroll.jumpTo(600);
    await tester.pump();
    await tester.tap(fold);
    await tester.pumpAndSettle();
    expect(find.text('27개 더 보기'), findsOneWidget);
    expect(tester.getTopLeft(find.text('row 0')).dy, greaterThanOrEqualTo(0));
  });

  testWidgets('the faded row still takes a tap', (tester) async {
    var tapped = -1;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ClampedColumn(
              id: 'tap-faded',
              visible: 2,
              children: [
                for (var i = 0; i < 6; i++)
                  InkWell(
                    onTap: () => tapped = i,
                    child: SizedBox(height: 40, child: Text('row $i')),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.text('row 2')), findsOneWidget);
    await tester.tap(find.text('row 2'));
    expect(tapped, 2);
  });
}

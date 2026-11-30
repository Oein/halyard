import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  Widget app(int n, {String id = 'a'}) => MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: ClampedColumn(id: id, visible: 3, children: [for (var i = 0; i < n; i++) Text('row $i')]),
      ),
    ),
  );

  testWidgets('a long list shows its first rows, fades the last, opens and closes', (tester) async {
    await tester.pumpWidget(app(10));
    expect(find.text('row 2'), findsOneWidget);
    expect(find.text('row 3'), findsNothing);
    expect(find.byType(ShaderMask), findsOneWidget, reason: 'the last row shown fades');
    await tester.tap(find.text('7개 더 보기'));
    await tester.pumpAndSettle();
    expect(find.text('row 9'), findsOneWidget);
    expect(find.byType(ShaderMask), findsNothing);
    await tester.tap(find.text('접기'));
    await tester.pumpAndSettle();
    expect(find.text('row 3'), findsNothing);
    expect(find.text('7개 더 보기'), findsOneWidget);
  });

  testWidgets('a list one row over shows as it is', (tester) async {
    await tester.pumpWidget(app(4, id: 'b'));
    expect(find.text('row 3'), findsOneWidget);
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
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/goal.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  Widget app(Widget child) => MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(child: SizedBox(width: 300, child: child)),
    ),
  );

  final long = List.filled(30, 'The work is still in progress and the user has not decided.').join(' ');

  testWidgets('long text folds to its lines with a more, and folds back', (tester) async {
    await tester.pumpWidget(app(ClampedText(long, maxLines: 4)));
    expect(find.text('더 보기'), findsOneWidget);
    expect(find.byType(ShaderMask), findsOneWidget);
    final folded = tester.getSize(find.byType(ClampedText)).height;
    await tester.tap(find.text('더 보기'));
    await tester.pump();
    expect(find.text('접기'), findsOneWidget);
    expect(tester.getSize(find.byType(ClampedText)).height, greaterThan(folded * 2));
    await tester.ensureVisible(find.text('접기'));
    await tester.tap(find.text('접기'));
    await tester.pump();
    expect(tester.getSize(find.byType(ClampedText)).height, folded);
  });

  testWidgets('short text shows as it is', (tester) async {
    await tester.pumpWidget(app(const ClampedText('Short.', maxLines: 4)));
    expect(find.text('더 보기'), findsNothing);
    expect(find.byType(ShaderMask), findsNothing);
  });

  testWidgets("the goal's long check folds in the inspector, not in its own panel", (tester) async {
    final goal = Goal.latest([
      TimelineEvent(
        seq: 1,
        kind: EventKind.goal,
        text: 'Keep trying until the pictures match the original.',
        input: {'status': 'checked', 'reason': long, 'checks': 3},
      ),
    ]);
    expect(goal, isNotNull);
    await tester.pumpWidget(app(GoalCard(goal!)));
    expect(find.text('더 보기'), findsOneWidget);
    await tester.pumpWidget(app(GoalCard(goal, clamp: false)));
    expect(find.text('더 보기'), findsNothing);
  });
}

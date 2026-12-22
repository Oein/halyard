import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  testWidgets('shows progress and ignores repeated presses until the action completes', (tester) async {
    final pending = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: AsyncActionButton(
            action: () {
              calls++;
              return pending.future;
            },
            builder: (onPressed, loading) => IconBtn(
              icon: Icons.archive_outlined,
              tooltip: '보관',
              onPressed: onPressed,
              loading: loading,
            ),
          ),
        ),
      ),
    );

    final button = find.byType(IconButton);
    await tester.tap(button);
    await tester.tap(button);
    await tester.pump();
    expect(calls, 1);
    expect(tester.widget<IconButton>(button).onPressed, isNull);
    expect(find.byType(Spinner), findsOneWidget);

    pending.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(button).onPressed, isNotNull);
    expect(find.byType(Spinner), findsNothing);
  });
}

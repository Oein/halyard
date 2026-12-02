import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  testWidgets('zoomed-out bottom controls and toast details receive taps', (tester) async {
    const message = 'First line\nSecond line\nThird line\nFourth line\nFull error';
    final inputFocus = FocusNode();
    addTearDown(inputFocus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        builder: (context, child) => Zoom(zoom: 0.7, child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => showToast(context, message),
                  child: const Text('오류 표시'),
                ),
                TextField(focusNode: inputFocus),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(inputFocus.hasFocus, isTrue);

    await tester.tap(find.text('오류 표시'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('자세히'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SelectableText, message), findsOneWidget);
  });

  testWidgets('a dialog fades and rises in, and out', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAppDialog<void>(
              context: context,
              builder: (_) => const AlertDialog(title: Text('hi')),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final scale = tester.widget<ScaleTransition>(
      find.ancestor(of: find.text('hi'), matching: find.byType(ScaleTransition)).first,
    );
    expect(scale.scale.value, inExclusiveRange(0.96, 1.0), reason: 'on its way up');
    await tester.pumpAndSettle();
    expect(scale.scale.value, 1.0);
    Navigator.of(tester.element(find.text('hi'))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 190));
    expect(find.text('hi'), findsNothing, reason: 'gone in 180ms');
  });

  testWidgets('Enter presses a confirm dialog\'s button, Esc cancels it', (tester) async {
    bool? answer;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => answer = await confirmAction(context, title: '지울까요?', body: '되돌릴 수 없습니다.'),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(answer, isTrue);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(answer, isFalse);
  });
}

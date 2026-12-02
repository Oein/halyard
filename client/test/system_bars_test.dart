import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/system_bars.dart';
import 'package:remote_cl/ui/theme.dart';

void main() {
  tearDown(() => debugKeepsOutOfSystemBars = null);

  // An Android phone: a 24dp status bar, a 48dp navigation bar.
  Future<(MediaQueryData, Rect)> pump(WidgetTester tester, {double keyboard = 0, bool on = true}) async {
    debugKeepsOutOfSystemBars = on;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 48);
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
    late MediaQueryData seen;
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Brightness.dark, Palette.dark),
        builder: (context, child) => SystemBars(child: child!),
        home: Builder(
          builder: (context) {
            seen = MediaQuery.of(context);
            return Scaffold(
              key: key,
              appBar: AppBar(title: const Text('t')),
              body: const SizedBox.expand(),
            );
          },
        ),
      ),
    );
    return (seen, tester.getRect(find.byKey(key)));
  }

  testWidgets('pages keep clear of the status and navigation bars', (tester) async {
    final (mq, rect) = await pump(tester);
    expect(rect, const Rect.fromLTWH(0, 24, 400, 728));
    expect(mq.padding, EdgeInsets.zero);
    expect(mq.viewPadding, EdgeInsets.zero);
    expect(mq.size, const Size(400, 728));
    // The app bar no longer makes room for a status bar it is not under.
    expect(tester.getRect(find.byType(AppBar)).top, 24);
    expect(tester.getSize(find.byType(AppBar)).height, kToolbarHeight);
  });

  testWidgets('with the keyboard up the page reaches it, not the navigation bar', (tester) async {
    final (mq, rect) = await pump(tester, keyboard: 300);
    // The navigation bar is under the keyboard: no strip is kept for it.
    expect(rect.bottom, 800);
    expect(mq.viewInsets.bottom, 300);
    expect(mq.padding.bottom, 0);
  });

  testWidgets('elsewhere the app draws as before', (tester) async {
    final (mq, rect) = await pump(tester, on: false);
    expect(rect, const Rect.fromLTWH(0, 0, 400, 800));
    expect(mq.padding.top, 24);
  });
}

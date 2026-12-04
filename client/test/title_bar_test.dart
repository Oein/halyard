import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var doubles = 0;

  setUp(() {
    doubles = 0;
    titleBarDoubleClick = () async => doubles++;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
  });

  Future<void> pumpBar(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: TitleBar(
              trailing: [IconButton(onPressed: () {}, icon: const Icon(Icons.settings))],
            ),
          ),
        ),
      ),
    );
  }

  // Pointer events carry the time they happened at, which a test gesture
  // leaves at zero unless told.
  var clock = Duration.zero;
  Future<void> click(WidgetTester tester, Offset at) async {
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kPrimaryButton);
    await g.down(at, timeStamp: clock);
    await g.up(timeStamp: clock);
    clock += const Duration(milliseconds: 50);
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> wait(WidgetTester tester, Duration d) async {
    clock += d;
    await tester.pump(d);
  }

  testWidgets('a double click on the bar\'s empty part asks for the window action', (tester) async {
    await pumpBar(tester);
    const empty = Offset(600, 20);
    await click(tester, empty);
    await click(tester, empty);
    expect(doubles, 1);
  });

  testWidgets('two quick clicks on different spots of the bar are not a double click', (tester) async {
    await pumpBar(tester);
    await click(tester, const Offset(400, 20));
    await click(tester, const Offset(460, 20));
    expect(doubles, 0);
  });

  testWidgets('two quick clicks on a bar button do not touch the window', (tester) async {
    await pumpBar(tester);
    final button = tester.getCenter(find.byIcon(Icons.settings));
    await click(tester, button);
    await click(tester, button);
    expect(doubles, 0);
  });

  testWidgets('clicks far apart in time are not a double click', (tester) async {
    await pumpBar(tester);
    const empty = Offset(600, 20);
    await click(tester, empty);
    await wait(tester, const Duration(milliseconds: 500));
    await click(tester, empty);
    expect(doubles, 0);
  });
}

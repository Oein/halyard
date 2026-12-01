// A big log pasted into the composer: does typing after it stay responsive?
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'composer_volume_test.dart' as cv;

String bigLog(int bytes) {
  final b = StringBuffer();
  var i = 0;
  while (b.length < bytes) {
    b.writeln('2026-12-01T10:00:${(i % 60).toString().padLeft(2, '0')}Z INFO worker[$i] processed request id=$i ok');
    i++;
  }
  return b.toString();
}

Future<void> pasteAndType(WidgetTester tester, cv.Setup s, int bytes, {required int maxKeystrokeMs}) async {
  final original = FlutterError.onError;
  final run = await cv.pumpSession(tester, s, {'state': 'idle'});
  final log = bigLog(bytes);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.getData') return {'text': log};
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

  await tester.tap(cv.input);
  await tester.pump();
  // Ctrl+V: the composer's own paste.
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  final f0 = tester.widget<TextField>(cv.input);
  if (f0.controller!.text.isEmpty) {
    // ignore: avoid_print
    // Pasteboard's channel has no handler in tests; the text goes in as a
    // phone keyboard's paste does (an IME edit, which skips _paste).
    print('ctrl+V did not land; pasting as an IME edit');
    final sw0 = Stopwatch()..start();
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: log,
        selection: TextSelection.collapsed(offset: log.length),
      ),
    );
    await tester.pump();
    // ignore: avoid_print
    print('paste frame ${sw0.elapsedMilliseconds}ms');
  }

  final field = tester.widget<TextField>(cv.input);
  final held = field.controller!.text.length;

  // Five keystrokes typed after the paste, timed from the edit to the frame.
  final times = <int>[];
  for (var k = 0; k < 5; k++) {
    final v = field.controller!.value;
    final t = '${v.text}x';
    final sw = Stopwatch()..start();
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: t,
        selection: TextSelection.collapsed(offset: t.length),
      ),
    );
    await tester.pump();
    sw.stop();
    times.add(sw.elapsedMilliseconds);
  }
  times.sort();
  final median = times[times.length ~/ 2];
  // ignore: avoid_print
  print(
    'VOLUME [paste ${bytes ~/ 1024}KB] ${s.name}: composer holds $held chars; '
    'keystroke ms ${times.join(',')} (median $median); errors ${run.errors.toSet()}',
  );
  await cv.done(tester);
  FlutterError.onError = original;

  expect(run.errors, isEmpty);
  // Either the paste stays out of the editable text (an attachment or chip),
  // or typing after it must still be quick.
  expect(
    held < 50 * 1024 || median <= maxKeystrokeMs,
    isTrue,
    reason: 'composer holds $held chars and each keystroke takes ${median}ms',
  );
}

void main() {
  // A 1MB log (a build or test run's output): typing one letter after it
  // should not take a third of a second (50ms: three frames).
  for (final s in [cv.phoneKb, cv.tablet, cv.desktop, cv.smallDesktop]) {
    testWidgets('1MB log pasted, then typed after: ${s.name}', (tester) async {
      await pasteAndType(tester, s, 1024 * 1024, maxKeystrokeMs: 50);
    });
  }
  testWidgets('400KB log pasted, then typed after: desktop', (tester) async {
    await pasteAndType(tester, cv.desktop, 400 * 1024, maxKeystrokeMs: 50);
  });
}

// An assistant reply with a 2000-line fenced code block must not turn into a
// tile tens of thousands of pixels tall: the block is clamped (or scrolls on
// its own) so the rest of the conversation stays one flick away, and its copy
// button is not scrolled off with the top of the block.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

const _devices = {
  'phone': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

void main() {
  setUpAll(() async {
    final loader = FontLoader('Inter');
    for (final f in ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']) {
      loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
    }
    await loader.load();
  });

  testWidgets('a 2000-line fenced code block stays within a screen height', (tester) async {
    addTearDown(tester.view.reset);
    final code = List.generate(2000, (i) => 'final value$i = compute($i); // line $i').join('\n');
    final reply = 'Here is the file:\n\n```dart\n$code\n```\n\nAfter the code.';
    final failures = <String>[];
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: MarkdownText(reply)),
          ),
        ),
      );
      await tester.pump();
      final md = tester.getSize(find.byType(MarkdownText));
      // ignore: avoid_print
      print('$name: markdown with a 2000-line code block is ${md.height.round()} px tall');
      if (md.height > size.height * 1.5) {
        failures.add('$name: reply is ${md.height.round()} px tall (screen ${size.height.round()})');
      }
    }
    await tester.pumpWidget(const SizedBox());
    expect(failures, isEmpty);
  });
}

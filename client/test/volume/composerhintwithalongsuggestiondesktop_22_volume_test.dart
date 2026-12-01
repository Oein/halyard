// A suggestion on desktop: the hint must still say how to take it (⇥ Tab).
// Measured with the app's own fonts, since the test font's square glyphs
// are about twice as wide as the real ones.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'composer_volume_test.dart' show Setup, desktop, pumpSession, done;

void main() {
  setUpAll(() async {
    for (final (family, files) in [
      ('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']),
      ('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']),
    ]) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
      }
      await loader.load();
    }
  });

  // A one-sentence next prompt, as Claude Code suggests (65 characters).
  const suggestion = 'Run the full test suite, then commit the upload fix and open a PR';
  for (final s in [
    // The full window: the cue fits (control).
    desktop,
    // A desktop split: the session in a narrow pane beside another.
    Setup('desktop 1280x800 pane 260', const Size(1280, 800), desktop: true, pane: 260),
    Setup('desktop 1280x800 pane 360', const Size(1280, 800), desktop: true, pane: 360),
  ]) {
    testWidgets('suggestion hint keeps the Tab cue visible: ${s.name}', (tester) async {
      final old = FlutterError.onError;
      final run = await pumpSession(tester, s, {'state': 'idle', 'suggestion': suggestion});
      final hint = find.textContaining('⇥ Tab');
      final built = hint.evaluate().length;
      final para = built == 0
          ? null
          : tester.renderObject<RenderParagraph>(find.descendant(of: hint, matching: find.byType(RichText)).first);
      final exceeded = para?.didExceedMaxLines;
      final width = para?.size.width ?? 0;
      await done(tester);
      // Restore before expecting, so a failure reports as one.
      FlutterError.onError = old;
      expect(built, 1, reason: 'the desktop hint carries the Tab cue');
      expect(run.errors, isEmpty);
      expect(
        exceeded,
        isFalse,
        reason: 'the 2-line hint is ellipsized at ${width.toStringAsFixed(0)}px wide, cutting off "⇥ Tab"',
      );
    });
  }
}

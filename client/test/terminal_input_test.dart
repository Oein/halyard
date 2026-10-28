// The patched xterm text input (packages/xterm): typing fast must not
// repeat characters, and composed (IME) text is sent once, when committed.
// ignore_for_file: implementation_imports
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/ui/custom_text_edit.dart';

void main() {
  late List<String> sent;
  late GlobalKey<CustomTextEditState> key;

  Future<CustomTextEditState> pump(WidgetTester tester) async {
    sent = [];
    key = GlobalKey<CustomTextEditState>();
    await tester.pumpWidget(
      MaterialApp(
        home: CustomTextEdit(
          key: key,
          focusNode: FocusNode(),
          onInsert: (t) => sent.add(t),
          onDelete: () => sent.add('<del>'),
          onComposing: (_) {},
          onAction: (_) {},
          onKeyEvent: (_, _) => KeyEventResult.ignored,
          child: const SizedBox(),
        ),
      ),
    );
    return key.currentState!;
  }

  TextEditingValue v(String text, {TextRange composing = TextRange.empty}) => TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
    composing: composing,
  );

  testWidgets('updates that arrive before a reset do not repeat text', (tester) async {
    final s = await pump(tester);
    // The platform keeps accumulating: "h", "he", "hel"...
    for (final t in ['h', 'he', 'hel', 'hell', 'hello']) {
      s.updateEditingValue(v(t));
    }
    expect(sent.join(), 'hello');
  });

  testWidgets('Korean composition is sent once, when committed', (tester) async {
    final s = await pump(tester);
    s.updateEditingValue(v('ㅎ', composing: const TextRange(start: 0, end: 1)));
    s.updateEditingValue(v('하', composing: const TextRange(start: 0, end: 1)));
    s.updateEditingValue(v('한', composing: const TextRange(start: 0, end: 1)));
    expect(sent, isEmpty);
    s.updateEditingValue(v('한'));
    s.updateEditingValue(v('한ㄱ', composing: const TextRange(start: 1, end: 2)));
    s.updateEditingValue(v('한글', composing: const TextRange(start: 1, end: 2)));
    s.updateEditingValue(v('한글'));
    expect(sent, ['한', '글']);
  });

  testWidgets('shorter text deletes', (tester) async {
    final s = await pump(tester);
    s.updateEditingValue(v('abc'));
    s.updateEditingValue(v('ab'));
    expect(sent, ['abc', '<del>']);
  });
}

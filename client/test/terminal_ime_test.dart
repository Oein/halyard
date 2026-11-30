import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/ui/custom_text_edit.dart';
import 'package:xterm/xterm.dart';

void main() {
  // Type, delete it all with Backspace (which the terminal takes itself),
  // type again: only the new text goes out.
  testWidgets('a deleted character does not come back with the next one', (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 400, height: 200, child: TerminalView(t, autofocus: true))),
      ),
    );
    await tester.pump();
    final edit = tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
    void field(String text, {TextRange composing = TextRange.empty}) => edit.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: composing,
      ),
    );
    field('가');
    field('가나');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    expect(out, ['가', '나', '\x7f', '\x7f']);
    out.clear();
    // The platform's field was emptied: the next character is all there is.
    field('다');
    expect(out, ['다']);
    out.clear();
    // A Korean syllable composed then committed after a deletion.
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    out.clear();
    field('ㄹ', composing: const TextRange(start: 0, end: 1));
    field('라', composing: const TextRange(start: 0, end: 1));
    field('라');
    expect(out, ['라']);
  });

  testWidgets('an update from before the field was emptied is not typed again', (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 400, height: 200, child: TerminalView(t, autofocus: true))),
      ),
    );
    await tester.pump();
    final edit = tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
    edit.updateEditingValue(const TextEditingValue(text: 'ab', selection: TextSelection.collapsed(offset: 2)));
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    out.clear();
    // Still on its way when the field was emptied.
    edit.updateEditingValue(const TextEditingValue(text: 'ab', selection: TextSelection.collapsed(offset: 2)));
    expect(out, isEmpty);
  });

  testWidgets("the soft keyboard's return is Enter, not a new line", (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 400, height: 200, child: TerminalView(t, autofocus: true))),
      ),
    );
    await tester.pump();
    final edit = tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
    void field(String text) => edit.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
    );
    field('hi');
    field('hi\n');
    expect(out, ['hi', '\r']);
    out.clear();
    // Text and its return in one update.
    field('hi\nyo\n');
    expect(out, ['yo', '\r']);
    out.clear();
    edit.updateEditingValue(const TextEditingValue(text: 'a\nb', selection: TextSelection.collapsed(offset: 3)));
    expect(out.join(), isNot(contains('\n')));
  });

  testWidgets('Korean goes out syllable by syllable while the last is still composed (iOS)', (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 400, height: 200, child: TerminalView(t, autofocus: true))),
      ),
    );
    await tester.pump();
    final edit = tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
    void field(String text, [int? from]) => edit.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: from == null ? TextRange.empty : TextRange(start: from, end: text.length),
      ),
    );
    // 가 → 간 (ㄴ may start the next syllable) → 가나: 가 is done.
    field('ㄱ', 0);
    field('가', 0);
    field('간', 0);
    expect(out, isEmpty);
    field('가나', 1);
    expect(out, ['가']);
    field('가난', 1);
    field('가나다', 2);
    expect(out, ['가', '나']);
    // A backspace inside the composed syllable sends nothing.
    field('가나ㄷ', 2);
    expect(out, ['가', '나']);
    // The syllable is finished (a space, or the keyboard commits it).
    field('가나다', 2);
    field('가나다 ');
    expect(out, ['가', '나', '다 ']);
  });
}

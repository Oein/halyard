import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:xterm/src/ui/custom_text_edit.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('Ctrl makes control characters of what it can', () {
    expect(StickyMods.controlChar('c'), '\x03');
    expect(StickyMods.controlChar('C'), '\x03');
    expect(StickyMods.controlChar('['), '\x1b');
    expect(StickyMods.controlChar(' '), '\x00');
    expect(StickyMods.controlChar('가'), isNull);
  });

  testWidgets('the key bar: sticky Ctrl and Alt, arrows as the program wants them, held arrows repeat', (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    final mods = StickyMods(t);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Column(
            children: [
              Expanded(child: TerminalView(t, autofocus: true, onTextInput: mods.apply)),
              TerminalKeyBar(terminal: t, mods: mods, onHide: () {}),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    final edit = tester.state<CustomTextEditState>(find.byType(CustomTextEdit));
    void type(String text) => edit.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
    );

    await tester.tap(find.text('esc'));
    expect(out, ['\x1b']);
    out.clear();

    // Ctrl, then "c" from the keyboard: ^C, and Ctrl lets go.
    await tester.tap(find.text('ctrl'));
    await tester.pump();
    expect(mods.ctrl, isTrue);
    type('c');
    expect(out, ['\x03']);
    expect(mods.ctrl, isFalse);
    out.clear();
    type('cd');
    expect(out, ['d'], reason: 'plain again');
    out.clear();

    // A double tap holds it.
    await tester.tap(find.text('ctrl'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('ctrl'));
    await tester.pump();
    expect(mods.ctrlLocked, isTrue);
    type('cda');
    type('cdab');
    expect(out, ['\x01', '\x02']);
    await tester.tap(find.text('ctrl'));
    await tester.pump();
    expect(mods.ctrl || mods.ctrlLocked, isFalse);
    out.clear();

    // Alt puts Esc before.
    await tester.tap(find.text('alt'));
    await tester.pump();
    type('cdabx');
    expect(out, ['\x1bx']);
    out.clear();

    // Arrows follow the program's cursor mode.
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    expect(out, ['\x1b[A']);
    out.clear();
    t.write('\x1b[?1h'); // application cursor keys
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    expect(out, ['\x1bOA']);
    out.clear();

    // Held, an arrow repeats.
    final g = await tester.startGesture(tester.getCenter(find.byIcon(Icons.keyboard_arrow_left)));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 300));
    await g.up();
    expect(out.length, greaterThan(3));
    expect(out.toSet(), {'\x1bOD'});
    out.clear();

    await tester.tap(find.text('⇧tab'));
    expect(out, ['\x1b[Z']);
  });
}

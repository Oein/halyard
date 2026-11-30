import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

// Claude Code turns on mouse reporting (SGR); clicks and the wheel in the
// terminal reach it as reports.
void main() {
  standardMouse();
  testWidgets('clicks and the wheel are reported to the program', (tester) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    t.write('\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1006hhello\r\n');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 600, height: 300, child: TerminalView(t))),
      ),
    );
    await tester.pump();
    await tester.tapAt(const Offset(40, 20), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 400));
    expect(out, hasLength(2));
    expect(out[0], matches(RegExp(r'^\x1b\[<0;\d+;\d+M$')));
    expect(out[1], matches(RegExp(r'^\x1b\[<0;\d+;\d+m$')));
    out.clear();
    final p = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(p.hover(const Offset(100, 100)));
    await tester.sendEventToBinding(p.scroll(const Offset(0, 60)));
    await tester.pump();
    // Wheel down is button 65 (64 would be up; 68/69 mean Shift held).
    expect(out, isNotEmpty);
    expect(out.every((s) => s.startsWith('\x1b[<65;')), isTrue, reason: '$out');
  });
}

void standardMouse() {
  Future<(Terminal, List<String>, TerminalController)> pump(WidgetTester tester, String modes) async {
    final out = <String>[];
    final t = Terminal(onOutput: out.add);
    final c = TerminalController();
    t.write('$modes hello world\r\nsecond line here\r\n');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 600, height: 300, child: TerminalView(t, controller: c)),
        ),
      ),
    );
    await tester.pump();
    return (t, out, c);
  }

  testWidgets('a program tracking drags gets the press, the motion and the release', (tester) async {
    final (_, out, c) = await pump(tester, '\x1b[?1049h\x1b[?1002h\x1b[?1006h');
    final g = await tester.startGesture(const Offset(40, 20), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await g.moveTo(const Offset(140, 20));
    await tester.pump();
    await g.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(out.first, matches(RegExp(r'^\x1b\[<0;\d+;\d+M$')));
    expect(out.any((s) => RegExp(r'^\x1b\[<32;\d+;\d+M$').hasMatch(s)), isTrue, reason: '$out');
    expect(out.last, matches(RegExp(r'^\x1b\[<0;\d+;\d+m$')));
    expect(c.selection, isNull, reason: 'the program selects, not the terminal');
  });

  testWidgets('Shift keeps a drag to the terminal: it selects, the program hears nothing', (tester) async {
    final (_, out, c) = await pump(tester, '\x1b[?1049h\x1b[?1002h\x1b[?1006h');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final g = await tester.startGesture(const Offset(40, 20), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await g.moveTo(const Offset(140, 20));
    await tester.pump();
    await g.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump(const Duration(milliseconds: 400));
    expect(out, isEmpty);
    expect(c.selection, isNotNull);
  });

  testWidgets('any-event tracking hears the pointer move, once per cell', (tester) async {
    final (_, out, _) = await pump(tester, '\x1b[?1049h\x1b[?1003h\x1b[?1006h');
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(100, 100));
    await tester.pump();
    await g.moveTo(const Offset(101, 100)); // same cell
    await g.moveTo(const Offset(160, 100));
    await tester.pump();
    final moves = out.where((s) => s.startsWith('\x1b[<35;')).toList();
    expect(moves.length, 2, reason: '$out');
    await g.removePointer();
  });

  testWidgets('a triple click selects the line', (tester) async {
    final (t, _, c) = await pump(tester, '');
    for (var i = 0; i < 3; i++) {
      await tester.tapAt(const Offset(30, 10), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(c.selection, isNotNull);
    expect(t.buffer.getText(c.selection).trim(), 'hello world');
  });
}

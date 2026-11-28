import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

// Claude Code turns on mouse reporting (SGR); clicks and the wheel in the
// terminal reach it as reports.
void main() {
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

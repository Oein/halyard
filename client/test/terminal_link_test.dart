import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
import 'package:xterm/xterm.dart';

void main() {
  test('the link under a cell, across a wrapped line', () {
    final t = Terminal()..resize(30, 10);
    t.write('see https://example.com/abcdefghij. ok\r\n');
    t.write('plain line\r\n');
    expect(urlAt(t, const CellOffset(6, 0)), 'https://example.com/abcdefghij');
    // The address runs onto the next row (30 columns): still the whole of it.
    expect(urlAt(t, const CellOffset(1, 1)), 'https://example.com/abcdefghij');
    expect(urlAt(t, const CellOffset(0, 0)), isNull);
    expect(urlAt(t, const CellOffset(3, 2)), isNull);
  });
}

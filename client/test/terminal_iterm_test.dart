import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/themes.dart';

void main() {
  test('copy on select is kept in the terminal settings, on by default', () {
    expect(const TerminalPrefs().copyOnSelect, isTrue);
    final off = TerminalPrefs.fromJson(const TerminalPrefs().copyWith(copyOnSelect: false).toJson());
    expect(off.copyOnSelect, isFalse);
    expect(TerminalPrefs.fromJson(const {}).copyOnSelect, isTrue);
  });
}

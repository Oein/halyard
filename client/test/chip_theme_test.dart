import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';

void main() {
  for (final b in Brightness.values) {
    testWidgets('a picked chip keeps its label readable ($b)', (tester) async {
      final theme = buildTheme(b);
      late Palette p;
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                p = Palette.of(context);
                return Row(
                  children: [
                    ChoiceChip(label: const Text('Claude'), selected: true, onSelected: (_) {}),
                    ChoiceChip(label: const Text('Codex'), selected: false, onSelected: (_) {}),
                  ],
                );
              },
            ),
          ),
        ),
      );
      Color? textColor(String s) => DefaultTextStyle.of(tester.element(find.text(s))).style.color;
      final fill = theme.chipTheme.color!.resolve({WidgetState.selected});
      expect(textColor('Claude'), p.accent);
      expect(fill, p.accentSoft);
      expect(textColor('Claude'), isNot(fill));
      expect(textColor('Codex'), p.text);
    });
  }
}

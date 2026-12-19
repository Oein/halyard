// A Bash call whose command is a long heredoc (Claude writing a file with
// `cat > f <<EOF`): opening its row must not lay out every command line.
// The output is clamped to 30 lines; the command should be clamped as well.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/sticky_fold.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';

int _seq = 1;
TimelineEvent _ev(String kind, {String text = '', String? name, Map<String, dynamic>? input, String? id}) =>
    TimelineEvent(seq: _seq++, kind: kind, text: text, toolName: name, input: input, toolUseId: id, uuid: 'u$_seq');

Widget _host(List<TimelineItem> items) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: AttachmentScope(
      load: (_) async => Uint8List(0),
      read: (_, _) async => Uint8List(0),
      child: ChatActions(
        onRewind: null,
        agents: const [],
        onOpenAgent: (_) {},
        child: StickyFold(
          child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
        ),
      ),
    ),
  ),
);

List<TimelineItem> _items(List<TimelineEvent> evs) => buildItems(evs, {
  for (final e in evs)
    if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
});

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

  for (final n in [400, 5000]) {
    testWidgets('opened Bash row with a $n-line heredoc command stays bounded (desktop)', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      final command = [
        "cat > src/big.py <<'EOF'",
        for (var i = 0; i < n; i++) 'print("line $i of the generated file")',
        'EOF',
      ].join('\n');
      final use = _ev(EventKind.toolUse, name: 'Bash', id: 't1', input: {'command': command});
      final res = _ev(EventKind.toolResult, id: 't1', text: '');
      await tester.pumpWidget(_host(_items([use, res])));
      await tester.pump();
      // Open the row.
      await tester.tap(find.text('Bash').first);
      await tester.pump();
      expect(find.byType(ShellView), findsOneWidget);
      final h = tester.getSize(find.byType(ShellView)).height;
      // A clamped command (a few lines) plus a "show all" button is a few
      // hundred pixels; every line laid out is ~18px each.
      expect(h, lessThanOrEqualTo(1200), reason: 'ShellView is ${h.toStringAsFixed(0)}px tall for $n command lines');
      await tester.pumpWidget(const SizedBox());
    });
  }
}

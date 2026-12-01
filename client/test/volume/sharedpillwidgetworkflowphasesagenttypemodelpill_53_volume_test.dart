// A Workflow call's phase pills (and any other Pill holding long text) must
// shrink to the width they are given instead of overflowing on a phone.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';

Future<List<String>> _pumpCollect(WidgetTester tester, Widget w) async {
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(w);
    await tester.pump();
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

Widget _host(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child),
  ),
);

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

  final longPhase = 'Review every changed file in the server and client for correctness bugs and report them ranked';
  final script =
      '''
export const meta = {
  name: 'volume-review',
  description: 'Check how the UI handles large inputs',
  phases: [
    { title: '$longPhase' },
    { title: 'Verify each candidate finding with a reproducing widget test that fails on the current code' },
  ],
}
export default async function run() {}
''';

  for (final MapEntry(key: name, value: size) in {
    'phone': const Size(390, 844),
    'tablet': const Size(820, 1180),
  }.entries) {
    testWidgets('Workflow phase pills with long titles fit: $name', (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      final errors = await _pumpCollect(tester, _host(ToolInputView(name: 'Workflow', input: {'script': script})));
      expect(errors, isEmpty, reason: 'phase pills overflowed at $name');
      for (final pill in tester.widgetList<Pill>(find.byType(Pill))) {
        final r = tester.getRect(find.byWidget(pill));
        expect(r.right, lessThanOrEqualTo(size.width), reason: 'pill "${pill.text}" runs off screen');
      }
    });
  }

  testWidgets('a Pill with a long label inside a narrow Row does not overflow', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    final errors = await _pumpCollect(
      tester,
      _host(
        Row(
          children: [
            const Text('model'),
            const SizedBox(width: 6),
            Flexible(
              child: Pill('claude-opus-5-5-20261101-extended-thinking-1m-context-preview ' * 2, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
    expect(errors, isEmpty);
  });
}

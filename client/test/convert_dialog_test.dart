import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/convert_dialog.dart';
import 'package:remote_cl/ui/theme.dart';

void main() {
  final agents = [
    CodingAgent(id: 'claude', name: 'Claude Code', installed: true),
    CodingAgent(id: 'codex', name: 'Codex', installed: true),
    CodingAgent(id: 'pi', name: 'Pi'),
    CodingAgent(id: 'aider', name: 'Aider', installed: true),
  ];

  test('targets are the other installed agents sailboat can write for', () {
    expect(convertTargets(agents, null).map((a) => a.id), ['codex']);
    expect(convertTargets(agents, 'codex').map((a) => a.id), ['claude']);
    expect(convertTargets(agents, 'antigravity').map((a) => a.id), ['claude', 'codex']);
    expect(convertTargets(agents, 'aider'), isEmpty);
  });

  testWidgets('the dialog returns the agent picked', (tester) async {
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => picked = await showConvertDialog(context, convertTargets(agents, 'pi')),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex'));
    await tester.pumpAndSettle();
    expect(picked, 'codex');
  });
}

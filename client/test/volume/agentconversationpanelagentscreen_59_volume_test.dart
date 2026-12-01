// A running subagent's panel (AgentScreen) polls every 2 s. When the agent
// makes another tool call, the new row lands at index 0 of the reversed
// list: a row the user opened must stay open, as it does in TimelineList.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/agents.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key, this.fn)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final dynamic Function(String method, Object? params) fn;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      fn(method, params);
}

List<Map<String, dynamic>> _events(int calls) => [
  {'seq': 1, 'kind': 'user', 'text': 'look around the repo'},
  for (var i = 0; i < calls; i++) ...[
    {
      'seq': 10 + i * 2,
      'kind': 'tool_use',
      'toolUseId': 'tu$i',
      'toolName': 'Bash',
      'input': {'command': 'echo step-$i', 'description': 'step $i'},
    },
    {'seq': 11 + i * 2, 'kind': 'tool_result', 'toolUseId': 'tu$i', 'text': 'OUTPUT-OF-STEP-$i'},
  ],
];

void main() {
  for (final (name, size) in [('phone', Size(390, 844)), ('desktop', Size(1280, 800))]) {
    testWidgets('an opened tool row stays open when the running agent adds a call ($name)', (tester) async {
      debugIsDesktop = name == 'desktop';
      addTearDown(() => debugIsDesktop = null);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      var calls = 5;
      final agent = {'id': 'a1', 'type': 'Explore', 'description': 'Explore the repo', 'running': true};
      final conn = _FnConn(key, (method, params) {
        if (method == 'session.agent') return {'agent': agent, 'events': _events(calls)};
        return method.endsWith('.list') ? const [] : {};
      });
      final ctl = conn.controller('s');
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: AgentScreen(ctl: ctl, agent: AgentInfo.fromJson(agent)),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.textContaining('OUTPUT-OF-STEP-4'), findsNothing, reason: 'rows start closed');
      // Open the newest call's row.
      await tester.tap(find.textContaining('step-4').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('OUTPUT-OF-STEP-4'), findsWidgets, reason: 'the tapped row opened');

      // The agent makes one more call; the next poll picks it up.
      calls = 6;
      await tester.pump(const Duration(seconds: 2));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.textContaining('step-5'), findsWidgets, reason: 'the poll brought the new call');
      expect(
        find.textContaining('OUTPUT-OF-STEP-4'),
        findsWidgets,
        reason: 'the row the user opened closed when a new call arrived below it',
      );
      expect(find.textContaining('OUTPUT-OF-STEP-5'), findsNothing, reason: 'the new row opened in its place');

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }
}

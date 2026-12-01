// The all-agents and all-tasks panels (phones and narrow windows) with a very
// long session: 1500 subagents / background tasks, 20 still running. The panel
// should build its rows lazily (about a screenful), and the per-second clock
// of the running rows should not rebuild every row.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/agents.dart';
import 'package:remote_cl/ui/tasks.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : {};
}

void main() {
  for (final (label, open, field) in [('agents', showAgents, 'agents'), ('tasks', showTasks, 'tasks')]) {
    for (final (name, size) in [('phone', const Size(390, 844)), ('tablet', const Size(820, 1180))]) {
      testWidgets('all $label panel with 1500 entries (20 running) on $name: rows are built lazily', (tester) async {
        debugIsDesktop = false;
        addTearDown(() => debugIsDesktop = null);
        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final ctl = _FnConn(key).controller('s');
        ctl.updateInfo(
          SessionInfo.fromJson({
            'id': 's',
            'state': 'working',
            field: [
              for (var i = 0; i < 1500; i++)
                {
                  'id': 'x$i',
                  'description': '$label $i',
                  'command': 'sleep $i',
                  'running': i < 20,
                  'startedAt': '2026-11-29T00:00:00Z',
                },
            ],
          }),
        );
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(onPressed: () => open(context, ctl), child: const Text('open')),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
        final built = find.byType(HoverTile).evaluate().length;
        final tick = Stopwatch()..start();
        await tester.pump(const Duration(seconds: 1));
        tick.stop();
        // ignore: avoid_print
        print('$label panel on $name: $built rows built at once; a clock tick took ${tick.elapsedMilliseconds} ms');
        // A screenful of ~40 px rows is a few dozen; a lazy list with its cache extent stays well under 200.
        expect(built, lessThanOrEqualTo(200), reason: 'every one of the 1500 rows is built in one Column');
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
        await tester.binding.setSurfaceSize(null);
      });
    }
  }
}

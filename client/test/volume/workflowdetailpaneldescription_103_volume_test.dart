// A workflow's detail panel when its description is very long. A finished
// run's description is the end record's summary (server: readEnd puts
// e.Summary there), which can be a whole multi-paragraph report. The
// description sits at the top of the detail list with no line cap, so the
// status line, the progress bar and the phases start screens down.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';
import 'package:remote_cl/ui/workflows.dart';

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
  // A summary as a workflow's end record carries it: several paragraphs.
  final summary = [
    for (var i = 0; i < 12; i++)
      'Finding $i: the pricing for region $i was verified against the provider page and the spreadsheet; '
          'three line items differed and were corrected, the rest matched within rounding.',
  ].join('\n\n');

  for (final (name, size, desktop, long) in [
    ('phone', const Size(390, 844), false, false),
    ('phone', const Size(390, 844), false, true),
    ('small desktop', const Size(1000, 640), true, true),
  ]) {
    testWidgets(
      'workflow detail on $name with a ${long ? 'long' : 'short'} description: the status line is on screen',
      (tester) async {
        debugIsDesktop = desktop;
        addTearDown(() => debugIsDesktop = null);
        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final ctl = _FnConn(key).controller('s');
        ctl.updateInfo(
          SessionInfo.fromJson({
            'id': 's',
            'state': 'idle',
            'workflows': [
              {
                'id': 'wf1',
                'name': 'cost-research',
                'description': long ? summary : 'Price it out',
                'phases': ['Research', 'Verify'],
                'phase': 'Verify',
                'done': 4,
                'total': 4,
                'running': false,
                'status': 'completed',
                'startedAt': '2026-11-29T00:00:00Z',
                'endedAt': '2026-11-29T00:23:16Z',
                'tokens': 848600,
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
                  child: TextButton(onPressed: () => showWorkflow(context, ctl, 'wf1'), child: const Text('open')),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final status = find.textContaining('완료 · 4/4', skipOffstage: false);
        // The detail is a ListView: a child far below the fold is not even built.
        expect(status, findsOneWidget, reason: 'the run status is not built at all: it is below the list cache extent');
        final top = tester.getTopLeft(status).dy;
        // ignore: avoid_print
        print('$name: status line top at $top px of ${size.height}');
        expect(
          top,
          lessThan(size.height * 0.6),
          reason: 'the long description pushes the run status below the first screen (top at $top px)',
        );

        await tester.pumpWidget(const SizedBox());
        await tester.binding.setSurfaceSize(null);
      },
    );
  }
}

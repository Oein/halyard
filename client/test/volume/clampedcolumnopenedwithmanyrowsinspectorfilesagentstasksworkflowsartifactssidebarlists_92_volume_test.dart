// A ClampedColumn opened in full ('N개 더 보기') with many rows: the inspector's
// changed-files list with a big refactor's worth of files. Opened, it should
// still build only about what can be seen (or a page of rows), not every row
// at once in one eager Column inside the inspector's ListView.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/inspector.dart';
import 'package:remote_cl/ui/theme.dart';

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

List<TimelineEvent> _edits(int n) {
  var seq = 0;
  final out = <TimelineEvent>[];
  for (var i = 0; i < n; i++) {
    final id = 'e$i';
    out.add(
      TimelineEvent(
        seq: ++seq,
        kind: EventKind.toolUse,
        toolName: 'Edit',
        toolUseId: id,
        input: {'file_path': '/srv/app/lib/module_${i ~/ 50}/file_$i.dart', 'old_string': 'a', 'new_string': 'b\nc'},
      ),
    );
    out.add(TimelineEvent(seq: ++seq, kind: EventKind.toolResult, toolUseId: id, text: 'ok'));
  }
  return out;
}

void main() {
  for (final (name, size, width) in [
    ('desktop', const Size(1280, 800), 320.0),
    ('small desktop', const Size(1000, 640), 280.0),
    ('phone sheet', const Size(390, 844), 390.0),
  ]) {
    testWidgets('changed files opened with 2000 files on $name: rows are built lazily or paged', (tester) async {
      await tester.binding.setSurfaceSize(size);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      final ctl = conn.controller('s');
      ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'working', 'cwd': '/srv/app'}));
      ctl.addEvents(_edits(2000));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                height: size.height * 0.9,
                child: Inspector(ctl: ctl),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      // Which lists are open is kept by id for the whole app, so an earlier case may have opened it.
      final more = find.text('1993개 더 보기');
      final sw = Stopwatch();
      if (more.evaluate().isNotEmpty) {
        await tester.ensureVisible(more);
        await tester.pump(const Duration(milliseconds: 300));
        sw.start();
        await tester.tap(more);
        await tester.pump();
        sw.stop();
        await tester.pump(const Duration(milliseconds: 300));
      } else {
        expect(find.text('접기'), findsWidgets);
      }
      expect(tester.takeException(), isNull);
      final built = find.textContaining(RegExp(r'^lib/module_\d+/file_\d+\.dart$')).evaluate().length;
      // ignore: avoid_print
      print('$name: opening took ${sw.elapsedMilliseconds} ms; $built file rows built');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      await tester.binding.setSurfaceSize(null);
      // The view holds a few dozen 20 px rows; a page or a lazy list stays well under 300.
      expect(built, lessThanOrEqualTo(300), reason: 'opened, every one of the 2000 rows is built and laid out at once');
    });
  }
}

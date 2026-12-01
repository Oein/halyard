// The inspector beside a long session while Claude works: session info
// arrives up to every 200 ms while a reply streams, but the events have not
// changed. What the inspector builds from the events (changed files and
// their line counts, the plan, the goal) should not be worked out again for
// a notification that changed only the info.
import 'dart:collection';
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

/// An Edit's input that counts how often its old text is read: each read is
/// one more line count worked out for it.
var _reads = 0;

class _CountingInput extends MapBase<String, dynamic> {
  _CountingInput(this._m);
  final Map<String, dynamic> _m;
  @override
  dynamic operator [](Object? key) {
    if (key == 'old_string') _reads++;
    return _m[key];
  }

  @override
  void operator []=(String key, dynamic value) => _m[key] = value;
  @override
  void clear() => _m.clear();
  @override
  Iterable<String> get keys => _m.keys;
  @override
  dynamic remove(Object? key) => _m.remove(key);
}

List<TimelineEvent> _events(int edits, int lines) {
  var seq = 0;
  final out = <TimelineEvent>[];
  final body = List.filled(lines, 'line of code that changed').join('\n');
  for (var i = 0; i < edits; i++) {
    final id = 'e$i';
    out.add(
      TimelineEvent(
        seq: ++seq,
        kind: EventKind.toolUse,
        toolName: 'Edit',
        toolUseId: id,
        input: _CountingInput({
          'file_path': '/srv/app/lib/file_${i % 120}.dart',
          'old_string': body,
          'new_string': '$body\nmore',
        }),
      ),
    );
    out.add(TimelineEvent(seq: ++seq, kind: EventKind.toolResult, toolUseId: id, text: 'ok'));
  }
  return out;
}

Map<String, dynamic> _info(int n) => {
  'id': 's',
  'state': 'working',
  'running': true,
  'cwd': '/srv/app',
  'contextPercent': 40 + n % 10,
  'contextSize': 200000,
};

void main() {
  for (final (name, edits, lines) in [('moderate', 600, 40), ('heavy', 3000, 400)]) {
    testWidgets('$name session ($edits edits of $lines lines): info-only updates do not redo the file counts', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final ctl = _FnConn(key).controller('s');
      ctl.updateInfo(SessionInfo.fromJson(_info(0)));
      ctl.addEvents(_events(edits, lines));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topRight,
              child: SizedBox(width: 320, child: Inspector(ctl: ctl)),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('바뀐 파일 · 120'), findsOneWidget);

      final revision = ctl.revision;
      final before = _reads;
      final sw = Stopwatch()..start();
      // Two seconds of a streaming reply: ten info updates, no new events.
      for (var i = 1; i <= 10; i++) {
        ctl.updateInfo(SessionInfo.fromJson(_info(i)));
        await tester.pump();
      }
      sw.stop();
      final redone = _reads - before;
      // ignore: avoid_print
      print(
        '$name: 10 info updates took ${sw.elapsedMilliseconds} ms '
        '(${(sw.elapsedMilliseconds / 10).toStringAsFixed(1)} ms each); '
        'Edit line counts worked out again $redone times ($edits edits)',
      );
      expect(ctl.revision, revision, reason: 'the events did not change');
      expect(
        redone,
        0,
        reason:
            'each info-only notification re-ran fileChanges over every Edit '
            '(${redone ~/ 10} line counts per update)',
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      await tester.binding.setSurfaceSize(null);
    });
  }
}

// A finished background task's panel (TaskScreen) with a long summary: a
// Codex task's summary is the last line of its output, which can be one
// long line (a JSON dump, a minified bundle report). The summary must not
// push the output pane off the screen or overflow the panel.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/tasks.dart';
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

void main() {
  for (final (name, size) in [('phone', Size(390, 844)), ('desktop', Size(1000, 640))]) {
    testWidgets('a long task summary leaves room for the output ($name)', (tester) async {
      debugIsDesktop = name == 'desktop';
      addTearDown(() => debugIsDesktop = null);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final summary = List.filled(250, '{"k":"value-x"}').join(','); // ~4k chars on one line
      final task = {
        'id': 't1',
        'kind': 'shell',
        'command': 'npm run build',
        'description': 'build',
        'running': false,
        'status': 'completed',
        'summary': summary,
      };
      final conn = _FnConn(key, (method, params) {
        if (method == 'task.output') return {'task': task, 'text': 'OUTPUT-LINE\n' * 40, 'truncated': false};
        return method.endsWith('.list') ? const [] : {};
      });
      final ctl = conn.controller('s');
      final errors = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = errors.add;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: TaskScreen(ctl: ctl, task: TaskInfo.fromJson(task)),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      FlutterError.onError = old;
      final overflow = errors.where((e) => '${e.exception}'.contains('overflowed')).toList();
      expect(overflow, isEmpty, reason: overflow.map((e) => '${e.exception}').join('\n'));
      final out = find.textContaining('OUTPUT-LINE');
      expect(out, findsWidgets, reason: 'the output loaded');
      final r = tester.getRect(out.first);
      expect(r.height, greaterThan(0));
      expect(r.top, lessThan(size.height - 40), reason: 'the output starts on screen ($r)');

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }
}

// A background task whose command is a long heredoc: the command block must
// stay bounded so the output area below it is still on screen and reachable.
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

final _heredoc = [
  "cat > /tmp/script.sh <<'EOF'",
  for (var i = 0; i < 120; i++) 'echo "line $i of a long heredoc the agent wrote into a background command"',
  'EOF',
].join('\n');

const _outputMarker = 'OUTPUT-FIRST-LINE';

void main() {
  for (final (name, size) in [('phone', Size(390, 844)), ('desktop panel', Size(820, 640))]) {
    testWidgets('a 120-line task command on $name keeps the output on screen', (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final task = {'id': 't', 'kind': 'shell', 'command': _heredoc, 'running': false, 'status': 'completed'};
      final conn = _FnConn(key, (method, params) {
        if (method == 'task.output') {
          return {'task': task, 'text': '$_outputMarker\n${'ok\n' * 200}', 'truncated': false};
        }
        return method.endsWith('.list') ? const [] : {};
      });
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: TaskScreen(ctl: conn.controller('s'), task: TaskInfo.fromJson(task)),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      } finally {
        FlutterError.onError = old;
      }

      // No layout overflow.
      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'errors: $errors');

      // The output's SelectableText exists, starts on screen and has room.
      final out = find.byWidgetPredicate((w) => w is SelectableText && (w.data ?? '').startsWith(_outputMarker));
      expect(out, findsOneWidget);
      final outRect = tester.getRect(out);
      expect(
        outRect.top,
        lessThan(size.height - 100),
        reason: 'output starts at ${outRect.top} on a ${size.height} screen',
      );

      // The command block takes a bounded share of the screen.
      final cmd = find.byWidgetPredicate((w) => w is SelectableText && (w.data ?? '').startsWith(r'$ cat > /tmp'));
      expect(cmd, findsOneWidget);
      final cmdBox = tester.getRect(find.ancestor(of: cmd, matching: find.byType(Container)).first);
      final visible = cmdBox.intersect(Offset.zero & size);
      expect(visible.height, lessThanOrEqualTo(size.height / 2), reason: 'command block ${cmdBox.height} px tall');

      await tester.pumpWidget(const SizedBox());
    });
  }
}

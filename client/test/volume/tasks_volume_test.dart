// Background task, agent and workflow panels with a lot in them: a long
// command, a long summary, a big error, hundreds of agents.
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
import 'package:remote_cl/ui/workflows.dart';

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

Future<List<String>> _pump(WidgetTester tester, Widget child, Size size, {double keyboard = 0}) async {
  await tester.binding.setSurfaceSize(size);
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(viewInsets: EdgeInsets.only(bottom: keyboard)),
            child: child,
          ),
        ),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

final _heredoc = [
  "cat > /tmp/script.sh <<'EOF'",
  for (var i = 0; i < 120; i++) 'echo "line $i of a long heredoc the agent wrote into a background command"',
  'EOF',
].join('\n');

void main() {
  for (final (name, size) in [('phone', Size(390, 844)), ('desktop panel', Size(820, 640))]) {
    testWidgets('a task with a 120-line command on $name: the output area', (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final task = {'id': 't', 'kind': 'shell', 'command': _heredoc, 'running': false, 'status': 'completed'};
      final conn = _FnConn(key, (method, params) {
        if (method == 'task.output') return {'task': task, 'text': 'ok\n' * 2000, 'truncated': true};
        return method.endsWith('.list') ? const [] : {};
      });
      final ctl = conn.controller('s');
      final errors = await _pump(tester, TaskScreen(ctl: ctl, task: TaskInfo.fromJson(task)), size);
      // ignore: avoid_print
      print('$name task screen errors: $errors');
      expect(errors.any((e) => e.contains('overflowed')), isFalse, reason: 'the command pushes the output off');
      await tester.pumpWidget(const SizedBox());
      await tester.binding.setSurfaceSize(null);
    });
  }

  testWidgets('a task with a long summary: unbounded under the command', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final task = {
      'id': 't',
      'kind': 'shell',
      'command': 'npm test',
      'running': false,
      'status': 'failed',
      'summary': List.filled(400, 'summary text').join(' '),
    };
    final conn = _FnConn(key, (method, params) {
      if (method == 'task.output') return {'task': task, 'text': 'x', 'truncated': false};
      return {};
    });
    final errors = await _pump(
      tester,
      TaskScreen(ctl: conn.controller('s'), task: TaskInfo.fromJson(task)),
      const Size(390, 844),
    );
    // ignore: avoid_print
    print('long summary errors: $errors');
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('the task output: 64KB in one SelectableText, laid out again each poll', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final task = {'id': 't', 'kind': 'shell', 'command': 'tail -f log', 'running': true};
    final text = List.filled(1300, 'a 50 character line of log output from the task..').join('\n');
    final conn = _FnConn(key, (method, params) {
      if (method == 'task.output') return {'task': task, 'text': text, 'truncated': true};
      return {};
    });
    await _pump(tester, TaskScreen(ctl: conn.controller('s'), task: TaskInfo.fromJson(task)), const Size(390, 844));
    final sw = Stopwatch()..start();
    await tester.pump(const Duration(seconds: 2)); // a poll
    await tester.pump();
    sw.stop();
    // ignore: avoid_print
    print('poll frame with ${text.length} chars: ${sw.elapsedMilliseconds} ms');
    expect(find.byType(SelectableText), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('a huge error in an EmptyState does not overflow', (tester) async {
    final errors = await _pump(
      tester,
      Scaffold(
        body: EmptyState(
          icon: Icons.error_outline,
          title: '불러오지 못했습니다',
          body: List.filled(300, 'stack frame').join('\n'),
        ),
      ),
      const Size(390, 844),
    );
    // ignore: avoid_print
    print('EmptyState errors: $errors');
    expect(errors.any((e) => e.contains('overflowed')), isFalse);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('a workflow with 600 agents: its detail panel', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    final ctl = conn.controller('s');
    ctl.updateInfo(
      SessionInfo.fromJson({
        'id': 's',
        'state': 'working',
        'workflows': [
          {
            'id': 'w',
            'name': 'audit ' * 30,
            'description': List.filled(200, 'a long description of the workflow').join(' '),
            'running': true,
            'phases': [for (var i = 0; i < 10; i++) 'phase $i ${'long phase name ' * 10}'],
            'phase': 'phase 3 ${'long phase name ' * 10}',
            'done': 300,
            'total': 600,
            'agents': [
              for (var i = 0; i < 600; i++)
                {
                  'id': 'a$i',
                  'description': 'agent $i ${'x' * 200}',
                  'phase': 'phase ${i % 10} ${'long phase name ' * 10}',
                  'running': i % 3 == 0,
                  'activity': 'Read ${'y' * 300}',
                  'tokens': 1234567,
                },
            ],
          },
        ],
      }),
    );
    await tester.binding.setSurfaceSize(const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(onPressed: () => showWorkflow(context, ctl, 'w'), child: const Text('open')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    final sw = Stopwatch()..start();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    sw.stop();
    expect(tester.takeException(), isNull);
    // ignore: avoid_print
    print('workflow detail with 600 agents: ${sw.elapsedMilliseconds} ms to open');
    // A tick of the clock rebuilds all of it.
    final tick = Stopwatch()..start();
    await tester.pump(const Duration(seconds: 1));
    tick.stop();
    // ignore: avoid_print
    print('workflow detail tick: ${tick.elapsedMilliseconds} ms');
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });
  testWidgets('all agents panel with 1500 agents: built lazily', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    final ctl = conn.controller('s');
    ctl.updateInfo(
      SessionInfo.fromJson({
        'id': 's',
        'state': 'working',
        'agents': [
          for (var i = 0; i < 1500; i++)
            {'id': 'a$i', 'description': 'agent $i', 'running': i < 20, 'startedAt': '2026-11-29T00:00:00Z'},
        ],
      }),
    );
    await tester.binding.setSurfaceSize(const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(onPressed: () => showAgents(context, ctl), child: const Text('open')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final built = find.byType(HoverTile).evaluate().length;
    final tick = Stopwatch()..start();
    await tester.pump(const Duration(seconds: 1));
    tick.stop();
    // ignore: avoid_print
    print('agents panel: $built rows built at once; a clock tick took ${tick.elapsedMilliseconds} ms');
    expect(built, lessThanOrEqualTo(200));
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });
}

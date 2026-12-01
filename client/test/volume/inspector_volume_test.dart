// How the inspector copes with a lot: many todos with long text, many
// changed files, many agents, workflows, tasks and ports, on a phone
// sheet, a tablet and a desktop inspector column.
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

final _long = List.filled(40, '아주 긴 할 일 설명입니다').join(' ');

List<TimelineEvent> _events({int todos = 0, int edits = 0, int editLines = 3}) {
  var seq = 0;
  final out = <TimelineEvent>[];
  if (todos > 0) {
    out.add(
      TimelineEvent(
        seq: ++seq,
        kind: EventKind.toolUse,
        toolName: 'TodoWrite',
        toolUseId: 'todo',
        input: {
          'todos': [
            for (var i = 0; i < todos; i++) {'content': '$i $_long', 'status': i.isEven ? 'completed' : 'pending'},
          ],
        },
      ),
    );
  }
  final body = List.filled(editLines, 'line of code that changed').join('\n');
  for (var i = 0; i < edits; i++) {
    final id = 'e$i';
    out.add(
      TimelineEvent(
        seq: ++seq,
        kind: EventKind.toolUse,
        toolName: 'Edit',
        toolUseId: id,
        input: {
          'file_path': '/srv/app/some/deeply/nested/folder/structure/that/goes/on/file_$i.dart',
          'old_string': body,
          'new_string': '$body\nmore',
        },
      ),
    );
    out.add(TimelineEvent(seq: ++seq, kind: EventKind.toolResult, toolUseId: id, text: 'ok'));
  }
  return out;
}

Map<String, dynamic> _info({int agents = 0, int workflows = 0, int tasks = 0, int ports = 0, int artifacts = 0}) => {
  'id': 's',
  'state': 'working',
  'cwd': '/srv/app',
  'model': 'claude-opus-' * 10,
  'branch': 'feature/${'very-long-branch-name-' * 8}',
  'agents': [
    for (var i = 0; i < agents; i++)
      {'id': 'a$i', 'description': 'agent $i $_long', 'running': i < 3, 'type': 'general-purpose' * 3},
  ],
  'workflows': [
    for (var i = 0; i < workflows; i++)
      {'id': 'w$i', 'name': 'workflow $i $_long', 'running': i < 2, 'done': 3, 'total': 9, 'phase': 'phase ' * 20},
  ],
  'tasks': [
    for (var i = 0; i < tasks; i++)
      {'id': 't$i', 'command': 'npm run ${'x' * 300}', 'running': i < 2, 'lastEvent': 'y' * 300},
  ],
  'ports': [
    for (var i = 0; i < ports; i++) {'port': 3000 + i, 'label': 'server $i $_long', 'path': '/'},
  ],
  'artifacts': [
    for (var i = 0; i < artifacts; i++) {'url': 'https://claude.ai/artifact/$i', 'title': 'page $i $_long'},
  ],
};

Future<List<String>> _pump(WidgetTester tester, Widget child, Size size) async {
  await tester.binding.setSurfaceSize(size);
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), home: child));
    await tester.pump();
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

void main() {
  tearDown(() {});

  for (final (name, size, width) in [
    ('phone sheet', const Size(390, 844), 390.0),
    ('tablet', const Size(820, 1180), 320.0),
    ('desktop', const Size(1280, 800), 320.0),
    ('small desktop', const Size(1000, 640), 280.0),
  ]) {
    testWidgets('inspector with lots of everything on $name: no overflow', (tester) async {
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      final ctl = conn.controller('s');
      ctl.updateInfo(SessionInfo.fromJson(_info(agents: 80, workflows: 40, tasks: 60, ports: 30, artifacts: 40)));
      ctl.addEvents(_events(todos: 120, edits: 600));
      final errors = await _pump(
        tester,
        Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: size.height * (name == 'phone sheet' ? 0.7 : 1),
              child: Inspector(ctl: ctl),
            ),
          ),
        ),
        size,
      );
      expect(errors, isEmpty);
      // The plan is not clamped: every todo line is a child of the list.
      final list = tester.widget<ListView>(find.byType(ListView).first);
      final delegate = list.childrenDelegate as SliverChildListDelegate;
      final todoChildren = delegate.children.where((w) => w.toString().contains('_Inset')).length;
      // ignore: avoid_print
      print('$name: inspector list has ${delegate.children.length} direct children ($todoChildren _Inset)');
      // How tall the plan is: scroll to the end of the list and read its extent.
      final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      // ignore: avoid_print
      print(
        '$name: inspector scroll extent ${pos.maxScrollExtent.round()} px over a ${pos.viewportDimension.round()} px view',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      await tester.binding.setSurfaceSize(null);
    });
  }

  testWidgets('120 long todos: the plan section is clamped', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key);
    final ctl = conn.controller('s');
    ctl.updateInfo(SessionInfo.fromJson(_info()));
    ctl.addEvents(_events(todos: 120));
    await _pump(
      tester,
      Scaffold(
        body: SizedBox(width: 320, child: Inspector(ctl: ctl)),
      ),
      const Size(1280, 800),
    );
    final first = tester.getTopLeft(find.textContaining('계획')).dy;
    final pos = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    // ignore: avoid_print
    print('todos: plan at $first, scroll extent ${pos.maxScrollExtent.round()} px');
    // Folded and clamped like the other sections, it no longer runs to thousands of pixels.
    expect(pos.maxScrollExtent, lessThan(2000), reason: 'the plan alone runs to thousands of pixels');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('the changed-files list opened with 5000 files: one page at a time', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key);
    final ctl = conn.controller('s');
    ctl.updateInfo(SessionInfo.fromJson(_info()));
    ctl.addEvents(_events(edits: 5000));
    await _pump(
      tester,
      Scaffold(
        body: SizedBox(width: 320, child: Inspector(ctl: ctl)),
      ),
      const Size(1280, 800),
    );
    final more = find.text('4993개 더 보기');
    expect(more, findsOneWidget);
    await tester.ensureVisible(more);
    final sw = Stopwatch()..start();
    await tester.tap(more);
    await tester.pump();
    sw.stop();
    final rows = find.byType(Tooltip).evaluate().length;
    // ignore: avoid_print
    print('files opened: ${sw.elapsedMilliseconds} ms for the frame; $rows Tooltip rows built at once');
    expect(rows, lessThanOrEqualTo(300), reason: 'every row is built, not only those in view');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('each controller notification recomputes fileChanges over every event', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key);
    final ctl = conn.controller('s');
    ctl.updateInfo(SessionInfo.fromJson(_info()));
    ctl.addEvents(_events(edits: 3000, editLines: 400));
    await _pump(
      tester,
      Scaffold(
        body: SizedBox(width: 320, child: Inspector(ctl: ctl)),
      ),
      const Size(1280, 800),
    );
    final sw = Stopwatch()..start();
    for (var i = 0; i < 10; i++) {
      ctl.updateInfo(SessionInfo.fromJson(_info()));
      await tester.pump();
    }
    sw.stop();
    // ignore: avoid_print
    print(
      '10 info updates with 3000 400-line edits: ${sw.elapsedMilliseconds} ms (${sw.elapsedMilliseconds / 10} ms each)',
    );
    final pure = Stopwatch()..start();
    fileChanges(ctl.events, ctl.results);
    pure.stop();
    // ignore: avoid_print
    print('fileChanges alone: ${pure.elapsedMilliseconds} ms');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
    await tester.binding.setSurfaceSize(null);
  });
}

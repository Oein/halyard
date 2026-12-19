// Observes how the timeline (messages, markdown, tool rows, attachments),
// the goal card and the session header hold up under large content at
// phone, tablet and desktop sizes. Prints measurements; asserts only what
// is noted as a finding.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/sticky_fold.dart';
import 'package:remote_cl/ui/stream_text.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

/// Collects layout errors (RenderFlex overflow and the like) while [body] runs.
Future<List<String>> _errors(Future<void> Function() body) async {
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) {
    final where = d.toString().split('\n').where((l) => l.contains('file:///') && l.contains('/lib/')).firstOrNull;
    errors.add('${d.exceptionAsString().split('\n').first} ${where?.split('/lib/').last ?? ''}');
  };
  try {
    await body();
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

void _size(WidgetTester tester, Size s, {double inset = 0}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = s;
  tester.view.viewInsets = FakeViewPadding(bottom: inset);
}

// A 1x1 transparent PNG.
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

int _seq = 1;
TimelineEvent _ev(String kind, {String text = '', String? name, Map<String, dynamic>? input, String? id}) =>
    TimelineEvent(seq: _seq++, kind: kind, text: text, toolName: name, input: input, toolUseId: id, uuid: 'u$_seq');

Widget _host(List<TimelineItem> items, {List<AgentInfo> agents = const [], List<WorkflowRun> workflows = const []}) =>
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: AttachmentScope(
          load: (_) async => Uint8List(0),
          read: (_, _) async => Uint8List(0),
          child: ChatActions(
            onRewind: null,
            agents: agents,
            workflows: workflows,
            onOpenAgent: (_) {},
            onOpenWorkflow: (_) {},
            child: StickyFold(
              child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
            ),
          ),
        ),
      ),
    );

List<TimelineItem> _items(List<TimelineEvent> evs) => buildItems(evs, {
  for (final e in evs)
    if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
});

const _devices = {
  'phone': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

void main() {
  tearDown(() => debugIsDesktop = null);
  // The app's own fonts, so widths are as on a device (Hangul still falls
  // back to the test font's square glyphs, about as wide as a real one).
  setUpAll(() async {
    for (final (family, files) in [
      ('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']),
      ('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']),
    ]) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
      }
      await loader.load();
    }
  });

  testWidgets('tool row header: a typical running subagent', (tester) async {
    addTearDown(tester.view.reset);
    for (final type in ['general-purpose', 'Explore', 'feature-dev:code-reviewer']) {
      for (final MapEntry(key: name, value: size) in {..._devices, 'narrow pane': const Size(320, 700)}.entries) {
        _size(tester, size);
        final use = _ev(EventKind.toolUse, name: 'Agent', id: 't1', input: {'description': 'Review the auth flow'});
        final agent = AgentInfo(
          id: 'a1',
          toolUseId: 't1',
          type: type,
          running: true,
          activity: 'Read lib/ui/session_view.dart',
        );
        final errs = await _errors(() async {
          await tester.pumpWidget(_host(_items([use]), agents: [agent]));
          await tester.pump();
        });
        // ignore: avoid_print
        print('agent "$type" header $name: ${errs.isEmpty ? 'ok' : errs.toSet()}');
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tool row header: long agent type and activity', (tester) async {
    addTearDown(tester.view.reset);
    for (final MapEntry(key: name, value: size) in {..._devices, 'narrow pane': const Size(320, 700)}.entries) {
      _size(tester, size);
      final use = _ev(
        EventKind.toolUse,
        name: 'Agent',
        id: 't1',
        input: {'description': 'Review the whole server package for regressions', 'prompt': 'x'},
      );
      final agent = AgentInfo(
        id: 'a1',
        toolUseId: 't1',
        type: 'feature-dev:code-architect-reviewer',
        running: true,
        activity: 'Reading /root/projects/remote-cl/server/internal/session/manager.go',
      );
      final errs = await _errors(() async {
        await tester.pumpWidget(_host(_items([use]), agents: [agent]));
        await tester.pump();
      });
      // ignore: avoid_print
      print('agent header $name: ${errs.isEmpty ? 'ok' : errs.toSet()}');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tool row header: long MCP tool name with a long agent-less summary and Edit counts', (tester) async {
    addTearDown(tester.view.reset);
    for (final MapEntry(key: name, value: size) in {..._devices, 'narrow pane': const Size(320, 700)}.entries) {
      _size(tester, size);
      final mcp = _ev(
        EventKind.toolUse,
        name: 'mcp__claude_ai_Claude_Docs__batch_operations_for_long_names',
        id: 'm1',
        input: {'container': 'x' * 400},
      );
      final edit = _ev(
        EventKind.toolUse,
        name: 'Edit',
        id: 'e1',
        input: {'file_path': '/a/b.dart', 'old_string': List.filled(40, 'a').join('\n'), 'new_string': 'b' * 10},
      );
      final errs = await _errors(() async {
        await tester.pumpWidget(_host(_items([mcp, edit])));
        await tester.pump();
      });
      // ignore: avoid_print
      print('mcp/edit header $name: ${errs.isEmpty ? 'ok' : errs.toSet()}');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('very long typed user message is clamped', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['phone']!);
    final text = List.generate(600, (i) => 'line $i of a very long typed message').join('\n');
    await tester.pumpWidget(_host(_items([_ev(EventKind.user, text: text)])));
    await tester.pump();
    final h = tester.getSize(find.byType(TimelineTile).first).height;
    // ignore: avoid_print
    print('600-line typed prompt: tile height ${h.round()} px');
    // A long message sent from the composer comes typed, not pasted: held
    // to its first lines with "더 보기", as the goal card holds a long goal.
    expect(find.byType(MoreButton), findsOneWidget, reason: '"더 보기" on a long typed prompt');
    expect(h, lessThan(_devices['phone']!.height / 2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('pasted text, opened, shows everything in one Text', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['phone']!);
    final paste = List.generate(5000, (i) => 'pasted line $i').join('\n');
    await tester.pumpWidget(_host(_items([_ev(EventKind.user, text: '<pasted_content>\n$paste\n</pasted_content>')])));
    await tester.pump();
    await tester.tap(find.textContaining('붙여넣은 텍스트'));
    final sw = Stopwatch()..start();
    await tester.pump();
    sw.stop();
    final h = tester.getSize(find.byType(TimelineTile).first).height;
    // ignore: avoid_print
    print('5000-line paste opened: tile height ${h.round()} px, frame ${sw.elapsedMilliseconds} ms');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('markdown: wide table, long URL, long code block', (tester) async {
    addTearDown(tester.view.reset);
    final header = '| ${List.generate(14, (i) => 'Column header $i').join(' | ')} |';
    final rule = '|${List.filled(14, '---').join('|')}|';
    final row = '| ${List.generate(14, (i) => 'value-$i-somewhat-long').join(' | ')} |';
    final table = [header, rule, row, row, row].join('\n');
    final url = 'https://example.com/${'a' * 400}';
    final code = '```dart\n${List.generate(2000, (i) => 'final v$i = compute($i); // ${'x' * 60}').join('\n')}\n```';
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      _size(tester, size);
      for (final (label, text) in [
        ('14-col table', table),
        ('long url/path', 'See $url and /very/long/${'path/' * 60}file.txt'),
        ('2000-line code', code),
      ]) {
        final errs = await _errors(() async {
          await tester.pumpWidget(_host(_items([_ev(EventKind.assistantText, text: text)])));
          await tester.pump();
        });
        final tile = tester.getSize(find.byType(TimelineTile).first);
        var extra = '';
        if (label == '14-col table') {
          final cell = tester.getSize(find.textContaining('Column header 0', findRichText: true).first);
          extra = ' header cell ${cell.width.round()}x${cell.height.round()}';
        }
        // ignore: avoid_print
        print('markdown $label $name: tile ${tile.height.round()} px$extra ${errs.isEmpty ? 'ok' : errs.toSet()}');
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Bash output on one huge line, and a 5000-line command', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['desktop']!);
    final use = _ev(EventKind.toolUse, name: 'Bash', id: 'b1', input: {'command': 'cat min.json'});
    final res = _ev(EventKind.toolResult, id: 'b1', text: '{"k":"${'v' * 200000}"}');
    final use2 = _ev(
      EventKind.toolUse,
      name: 'Bash',
      id: 'b2',
      input: {'command': List.generate(5000, (i) => 'echo $i').join('\n')},
    );
    final res2 = _ev(EventKind.toolResult, id: 'b2', text: 'ok');
    await tester.pumpWidget(_host(_items([use, res, use2, res2])));
    await tester.pump();
    var sw = Stopwatch()..start();
    await tester.tap(find.text('cat min.json'));
    await tester.pump();
    sw.stop();
    // ignore: avoid_print
    print('Bash 200k-char single line opened: frame ${sw.elapsedMilliseconds} ms');
    sw = Stopwatch()..start();
    await tester.tap(find.textContaining('echo 0 echo 1 echo 2').first, warnIfMissed: false);
    await tester.pump();
    sw.stop();
    final tiles = find.byType(ToolRow);
    final h = tester.getSize(tiles.first).height;
    // ignore: avoid_print
    print('Bash 5000-line command opened: row height ${h.round()} px, frame ${sw.elapsedMilliseconds} ms');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Agent prompt of 1500 lines, opened', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['phone']!);
    final use = _ev(
      EventKind.toolUse,
      name: 'Agent',
      id: 'p1',
      input: {'description': 'big', 'prompt': List.generate(1500, (i) => 'instruction $i').join('\n')},
    );
    await tester.pumpWidget(_host(_items([use, _ev(EventKind.toolResult, id: 'p1', text: 'done')])));
    await tester.pump();
    await tester.tap(find.text('big'));
    await tester.pump();
    final h = tester.getSize(find.byType(ToolRow).first).height;
    // ignore: avoid_print
    print('Agent 1500-line prompt opened: row height ${h.round()} px');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a long goal note and a long task note', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['phone']!);
    final goal = _ev(EventKind.goal, text: 'make it all work ' * 300, input: {'status': 'set'});
    final errs = await _errors(() async {
      await tester.pumpWidget(_host(_items([goal])));
      await tester.pump();
    });
    final h = tester.getSize(find.byType(TimelineTile).first).height;
    // ignore: avoid_print
    print('5100-char goal note: tile height ${h.round()} px ${errs.isEmpty ? 'ok' : errs.toSet()}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a prompt with 150 image attachments', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['phone']!);
    var loads = 0;
    final text = ['look', for (var i = 0; i < 150; i++) 'Attached file: /up/0000000$i-shot$i.png'].join('\n');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: AttachmentScope(
            load: (_) async {
              loads++;
              return _png;
            },
            child: TimelineList(items: _items([_ev(EventKind.user, text: text)])),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    while (tester.takeException() != null) {}
    final imgs = tester.widgetList<Image>(find.byType(Image));
    // ignore: avoid_print
    print('thumbnail providers: ${imgs.map((i) => i.image.runtimeType).toSet()} (ResizeImage would mean cacheWidth)');
    final thumbs = find.byType(FileThumb).evaluate().length;
    final h = tester.getSize(find.byType(TimelineTile).first).height;
    // ignore: avoid_print
    print('150 attachments: $thumbs thumbs built, $loads fetches, tile height ${h.round()} px');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('5000 items: lazily built', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['desktop']!);
    final evs = <TimelineEvent>[];
    for (var i = 0; i < 2500; i++) {
      evs.add(_ev(EventKind.toolUse, name: 'Read', id: 'r$i', input: {'file_path': '/a/$i.dart'}));
      evs.add(_ev(EventKind.toolResult, id: 'r$i', text: 'x\ny'));
    }
    final sw = Stopwatch()..start();
    final items = _items(evs);
    final built = sw.elapsedMilliseconds;
    await tester.pumpWidget(_host(items));
    await tester.pump();
    sw.stop();
    // ignore: avoid_print
    print(
      '${items.length} tool rows: buildItems $built ms, first frame ${sw.elapsedMilliseconds} ms, '
      '${find.byType(ToolRow).evaluate().length} rows built',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('session header with a long title and every pill, at narrow widths', (tester) async {
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    for (final w in [360.0, 420.0, 520.0, 680.0]) {
      final conn = _Conn(key);
      _size(tester, Size(w, 700));
      final errs = await _errors(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: SessionView(conn: conn, sessionId: 's', embedded: true),
            ),
          ),
        );
        conn
            .controller('s')
            .updateInfo(
              SessionInfo.fromJson({
                'id': 's',
                'state': 'working',
                'title': 'A very long session title ' * 8,
                'permissionMode': 'bypassPermissions',
                'branch': 'feature/${'x' * 80}',
                'cwd': '/root/${'deep/' * 30}',
                'model': 'claude-opus-5-5[1m]',
                'agents': [
                  for (var i = 0; i < 12; i++) {'id': 'a$i', 'running': true},
                ],
                'workflows': [
                  for (var i = 0; i < 3; i++) {'id': 'w$i', 'running': true},
                ],
                'tasks': [
                  for (var i = 0; i < 4; i++) {'id': 't$i', 'running': true},
                ],
              }),
            );
        conn.controller('s').addEvents([
          TimelineEvent(seq: 1, kind: EventKind.goal, text: 'g ' * 500, input: {'status': 'set'}),
        ]);
        await tester.pump();
        await tester.pump();
      });
      // ignore: avoid_print
      print('session header at ${w.round()} px: ${errs.isEmpty ? 'ok' : errs.toSet()}');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('phone with the keyboard up: input and send stay on screen with a long draft', (tester) async {
    debugIsDesktop = false;
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    _size(tester, const Size(390, 844));
    final errs = await _errors(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: SessionView(conn: conn, sessionId: 'k'),
        ),
      );
      conn.controller('k').updateInfo(SessionInfo.fromJson({'id': 'k', 'state': 'working', 'title': 'T ' * 100}));
      await tester.pump();
      final field = find.byType(TextField).last;
      await tester.tap(field);
      await tester.enterText(field, List.generate(400, (i) => 'draft line $i').join('\n'));
      _size(tester, const Size(390, 844), inset: 336);
      await tester.pump();
      await tester.pump();
    });
    final send = tester.getRect(find.bySemanticsLabel('보내기').last);
    // ignore: avoid_print
    print('phone+kb long draft: send button bottom ${send.bottom.round()} (keyboard top 508), ${errs.toSet()}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('session header with nothing extra, at split-pane widths', (tester) async {
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    for (final (label, extra) in [
      ('plain', <String, dynamic>{}),
      (
        'bypass + 2 agents',
        <String, dynamic>{
          'permissionMode': 'bypassPermissions',
          'agents': [
            {'id': 'a', 'running': true},
            {'id': 'b', 'running': true},
          ],
        },
      ),
    ]) {
      for (final w in [260.0, 300.0, 340.0, 420.0]) {
        final conn = _Conn(key);
        _size(tester, Size(w, 700));
        final errs = await _errors(() async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildTheme(Brightness.dark),
              home: Scaffold(
                body: SessionView(conn: conn, sessionId: 's', embedded: true),
              ),
            ),
          );
          conn
              .controller('s')
              .updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'working', 'title': 'Fix login', ...extra}));
          await tester.pump();
          await tester.pump();
        });
        // ignore: avoid_print
        print('header $label at ${w.round()} px: ${errs.isEmpty ? 'ok' : errs.toSet()}');
        await tester.pumpWidget(const SizedBox());
      }
    }
  });

  testWidgets('a long reply streaming in: each chunk parses it all again', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, _devices['desktop']!);
    final base = List.generate(3000, (i) => '- point $i about the change ${'word ' * 8}').join('\n');
    final items = _items([_ev(EventKind.user, text: 'go')]);
    await tester.pumpWidget(_host(withStreaming(items, _seq, base)));
    await tester.pump();
    final sw = Stopwatch()..start();
    for (var i = 0; i < 5; i++) {
      await tester.pumpWidget(_host(withStreaming(items, _seq, '$base\nmore $i')));
    }
    sw.stop();
    // ignore: avoid_print
    print('3000-line streaming reply: ${(sw.elapsedMilliseconds / 5).round()} ms per chunk');
    // The same text as a finished reply, built once, then the list rebuilt with the same items.
    final done = _items([_ev(EventKind.user, text: 'go'), _ev(EventKind.assistantText, text: screenToMarkdown(base))]);
    sw
      ..reset()
      ..start();
    await tester.pumpWidget(_host(done));
    sw.stop();
    final first = sw.elapsedMilliseconds;
    sw
      ..reset()
      ..start();
    await tester.pumpWidget(_host(done));
    sw.stop();
    // ignore: avoid_print
    print('same text finished: first build $first ms, rebuild with same items ${sw.elapsedMilliseconds} ms');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('queued prompt with "지금 보내기", /btw card header, at narrow widths', (tester) async {
    addTearDown(tester.view.reset);
    for (final w in [260.0, 320.0, 360.0, 390.0]) {
      _size(tester, Size(w, 700));
      final q = TimelineEvent(seq: 900, kind: EventKind.queued, text: 'and then fix the tests');
      final items = buildItems(
        [_ev(EventKind.user, text: 'go'), q],
        const {},
        btws: [Btw(id: 'b', question: 'what is this?', state: 'done', answer: 'ok')],
      );
      final errs = await _errors(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: ChatActions(
                onRewind: null,
                onSendNow: () async {},
                child: TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
              ),
            ),
          ),
        );
        await tester.pump();
      });
      // ignore: avoid_print
      print('queued/btw at ${w.round()} px: ${errs.isEmpty ? 'ok' : errs.toSet()}');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Workflow call opened with long phase titles and description', (tester) async {
    addTearDown(tester.view.reset);
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      _size(tester, size);
      final phases = List.generate(
        12,
        (i) => "{ title: 'Phase $i: ${'review the volume handling of every container ' * 2}' }",
      ).join(',\n');
      final script =
          "export const meta = { name: 'big', description: '${'Audit everything in depth. ' * 40}', "
          'phases: [\n$phases\n] };\nrun();';
      final use = _ev(EventKind.toolUse, name: 'Workflow', id: 'w1', input: {'script': script});
      final errs = await _errors(() async {
        await tester.pumpWidget(_host(_items([use, _ev(EventKind.toolResult, id: 'w1', text: 'started')])));
        await tester.pump();
        await tester.tap(find.text('big'));
        await tester.pump();
      });
      final h = tester.getSize(find.byType(ToolRow).first).height;
      // ignore: avoid_print
      print('workflow opened $name: row ${h.round()} px ${errs.isEmpty ? 'ok' : errs.toSet()}');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('pending permission card with a big command: phone with keyboard, small desktop', (tester) async {
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    for (final (label, size, inset, phone, count) in [
      ('phone', const Size(390, 844), 0.0, true, 1),
      ('phone+kb', const Size(390, 844), 336.0, true, 1),
      ('small desktop x3', const Size(1000, 640), 0.0, false, 3),
    ]) {
      debugIsDesktop = !phone;
      final conn = _Conn(key);
      _size(tester, size, inset: inset);
      final errs = await _errors(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: phone
                ? SessionView(conn: conn, sessionId: 'p')
                : Scaffold(
                    body: SessionView(conn: conn, sessionId: 'p', embedded: true),
                  ),
          ),
        );
        final ctl = conn.controller('p');
        ctl.updateInfo(SessionInfo.fromJson({'id': 'p', 'state': 'waiting', 'title': 'perm'}));
        for (var i = 0; i < count; i++) {
          ctl.addPending(
            PermissionRequest(
              sessionId: 'p',
              requestId: 'r$i',
              kind: 'tool',
              toolName: 'Bash',
              input: {'command': List.generate(200, (j) => 'echo $j').join('\n')},
              suggestions: [
                {
                  'type': 'addRules',
                  'rules': [
                    {'toolName': 'Bash', 'ruleContent': 'echo:*'},
                  ],
                },
              ],
              createdAt: DateTime(2026, 1, 1, 0, 0, i),
            ),
          );
        }
        await tester.pump();
        await tester.pump();
      });
      final send = tester.getRect(find.bySemanticsLabel('보내기').last);
      final allow = find.text('허용');
      final allowRect = allow.evaluate().isEmpty ? null : tester.getRect(allow.first);
      final visibleBottom = size.height - inset;
      // ignore: avoid_print
      print(
        'pending $label: send bottom ${send.bottom.round()}, first 허용 at ${allowRect?.top.round()} '
        '(visible bottom ${visibleBottom.round()}) ${errs.isEmpty ? 'ok' : errs.toSet()}',
      );
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('small desktop with the shell panel open and a 12-line draft', (tester) async {
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    for (final size in [const Size(1000, 640), const Size(1280, 800)]) {
      final conn = _Conn(key);
      _size(tester, size);
      final errs = await _errors(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: SessionView(conn: conn, sessionId: 'd', embedded: true, shellOpen: true),
            ),
          ),
        );
        conn.controller('d').updateInfo(SessionInfo.fromJson({'id': 'd', 'state': 'working', 'title': 'shell'}));
        await tester.pump();
        await tester.enterText(find.byType(TextField).first, List.generate(12, (i) => 'line $i').join('\n'));
        await tester.pump();
        await tester.pump();
      });
      final send = tester.getRect(find.bySemanticsLabel('보내기').last);
      // ignore: avoid_print
      print(
        'shell open ${size.width.round()}x${size.height.round()}: send bottom ${send.bottom.round()} '
        '${errs.isEmpty ? 'ok' : errs.toSet()}',
      );
      await tester.pumpWidget(const SizedBox());
    }
  });
}

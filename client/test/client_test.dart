import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/port_forward.dart';
import 'package:remote_cl/state/notices.dart';
import 'package:remote_cl/state/remote_file_copy.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/session_controller.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/agents.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/jobs.dart';
import 'package:remote_cl/ui/file_links.dart';
import 'package:remote_cl/ui/ports_screen.dart';
import 'package:remote_cl/ui/permission_card.dart';
import 'package:remote_cl/ui/split_layout.dart';
import 'package:remote_cl/ui/inspector.dart';
import 'package:remote_cl/ui/agent_icon.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/share_server.dart';
import 'package:remote_cl/ui/sticky_fold.dart';
import 'package:remote_cl/ui/tasks.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/themes.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/notification_center.dart';
import 'package:remote_cl/ui/widgets.dart';

TimelineEvent ev(
  int seq,
  String kind, {
  String text = '',
  String? id,
  String? name,
  Map<String, dynamic>? input,
  bool err = false,
}) => TimelineEvent(seq: seq, kind: kind, text: text, toolUseId: id, toolName: name, input: input, isError: err);

Future<ServerConn> fakeConn() async => ServerConn(
  profile: ServerProfile(serverId: 'x', name: 'test', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
  identity: await DhKeyPair.generate(),
  deviceName: 'test',
  onProfileChanged: () async {},
);

class _UploadServer implements ServerConn {
  final uploaded = BytesBuilder();
  Timer? retryTimer;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    expect(method, 'upload.put');
    final piece = params as Map<String, dynamic>;
    expect(piece['offset'] ?? 0, uploaded.length);
    uploaded.add(base64Decode(piece['data'] as String));
    return {'id': 'test-upload'};
  }

  /// A connection that never breaks: every piece goes up once.
  @override
  Future<void> sendFile(
    UploadSource src,
    Future<void> Function(Uint8List piece, int offset, bool last) put, {
    void Function(TransferProgress at)? progress,
    bool Function()? stop,
  }) => sendPieces(src, put, progress);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a shared page\'s address is a pairing link to the server it came from', () {
    final key = base64Url.encode(Uint8List(32)).replaceAll('=', '');
    final link = PairLink.fromSharePage(Uri.parse('https://rcl.example.com/share#c=tok_en-1&id=abc&k=$key&n=my+server'))!;
    expect(link.url, 'https://rcl.example.com');
    expect(link.code, 'tok_en-1');
    expect(link.serverId, 'abc');
    expect(link.name, 'my server');
    expect(link.serverKey, Uint8List(32));
    expect(PairLink.fromSharePage(Uri.parse('https://rcl.example.com/share')), isNull);
    expect(PairLink.fromSharePage(Uri.parse('https://rcl.example.com/share#c=tok&k=short')), isNull);
  });

  test('a guest types only where a share lets it', () {
    ServerConn conn(Map<String, dynamic> info) => ServerConn(
      profile: ServerProfile(serverId: 's', name: 's', url: 'http://x', serverKey: Uint8List(32)),
      identity: DhKeyPair(Uint8List(32), Uint8List(32)),
      deviceName: 'test',
      onProfileChanged: () async {},
    )..info = ServerInfo.fromJson(info);
    SessionInfo session(String id, String? project) =>
        SessionInfo.fromJson({'id': id, 'projectId': ?project, 'scratch': project == null, 'state': 'idle'});

    final owner = conn({'shares': true});
    expect(owner.isGuest, isFalse);
    expect(owner.canShare, isTrue);
    expect(owner.canChat(session('a', null)), isTrue);

    final guest = conn({
      'shares': true,
      'guest': {
        'grants': [
          {'kind': 'session', 'targetId': 'a', 'role': 'view'},
          {'kind': 'project', 'targetId': 'p', 'role': 'chat'},
        ],
      },
    });
    expect(guest.isGuest, isTrue);
    expect(guest.canShare, isFalse);
    expect(guest.canChat(session('a', null)), isFalse);
    expect(guest.canChat(session('b', 'p')), isTrue);
    expect(guest.canChat(session('c', 'q')), isFalse);
    expect(guest.canChat(null), isFalse);
    // Typing is not approving: only a full share has the session's all.
    expect(guest.fullAccess(session('b', 'p')), isFalse);
    expect(owner.fullAccess(session('a', null)), isTrue);
    final full = conn({
      'guest': {
        'grants': [
          {'kind': 'session', 'targetId': 'a', 'role': 'view'},
          {'kind': 'session', 'targetId': 'a', 'role': 'full'},
          {'kind': 'project', 'targetId': 'p', 'role': 'someday'},
        ],
      },
    });
    expect(full.fullAccess(session('a', null)), isTrue);
    expect(full.canChat(session('a', null)), isTrue);
    expect(full.canChat(session('b', 'p')), isFalse, reason: 'an unknown role reads only');
    expect(full.canCreateIn('p'), isFalse);
    expect(guest.canCreateIn('p'), isTrue);

    final share = ShareInfo.fromJson({'id': '1', 'kind': 'project', 'targetId': 'p', 'title': 'P', 'role': 'chat', 'webUrl': '', 'online': 2});
    expect(share.project, isTrue);
    expect(share.role, ShareRole.chat);
    expect(share.webUrl, isNull);
    expect(share.online, 2);
  });

  test('stream chunks leave server-wide state alone unless metadata changes', () {
    final first = <String, dynamic>{
      'id': 'long',
      'state': 'working',
      'streaming': 'first words',
      'tasks': [{'id': 'a', 'running': true}],
    };
    final later = <String, dynamic>{
      'id': 'long',
      'state': 'working',
      'streaming': 'first words plus more',
      'streamingCut': true,
      'tasks': [{'id': 'a', 'running': true}],
    };
    expect(sameSessionMetadata(first, later), isTrue);
    expect(sameSessionMetadata(first, {...later, 'state': 'idle'}), isFalse);
    expect(sameSessionMetadata(first, {...later, 'tasks': [{'id': 'a', 'running': false}]}), isFalse);
    expect(sameSessionMetadata(first, {...later}..remove('tasks')), isFalse);
  });

  test('file links resolve against the session directory on either platform', () {
    final relative = FileLink.parse('docs/Status%20Report.md:12:3', '/remote/work')!;
    expect((relative.path, relative.line, relative.column), ('/remote/work/docs/Status Report.md', 12, 3));
    final bare = FileLink.parse('STATUS.md:9', '/remote/work')!;
    expect((bare.path, bare.line), ('/remote/work/STATUS.md', 9));
    final windows = FileLink.parse('file:///C:/work/STATUS.md#L3-L5', null)!;
    expect((windows.path, windows.line), ('C:/work/STATUS.md', 3));
    final absolute = FileLink.parse('/srv/status.md#L8C2', '/remote/work')!;
    expect((absolute.path, absolute.line, absolute.column), ('/srv/status.md', 8, 2));
    final range = FileLink.parse('/srv/status.md#L8C2-L10C4', null)!;
    expect((range.path, range.line, range.column), ('/srv/status.md', 8, 2));
    final heading = FileLink.parse('STATUS.md:9#support-table', '/remote/work')!;
    expect((heading.path, heading.line), ('/remote/work/STATUS.md', 9));
    final artifact = FileLink.parse('sandbox:/mnt/data/Status%20Report.md', null)!;
    expect(artifact.path, '/mnt/data/Status Report.md');
    expect(FileLink.parse('sandbox://other-host/report.md', '/remote/work'), isNull);
    expect(FileLink.parse('sandbox:report.md', '/remote/work'), isNull);
    expect(FileLink.parse('https://example.com/STATUS.md', '/remote/work'), isNull);
    expect(FileLink.parse('file://other-host/srv/status.md', '/remote/work'), isNull);
    expect(FileLink.parse('#heading', '/remote/work'), isNull);
  });

  test('saving a remote copy adds an upload action with the original checksum', () async {
    final key = await DhKeyPair.generate();
    final dir = await Directory.systemTemp.createTemp('remote-copy-test-');
    addTearDown(() => dir.delete(recursive: true));
    final initial = Uint8List.fromList(utf8.encode('original'));
    final file = await File('${dir.path}/status.md').writeAsBytes(initial);
    final writes = <Map>[];
    final conn = _FnConn(key, (method, params) {
      expect(method, 'fs.write');
      writes.add(params as Map);
      return {};
    })..info = ServerInfo.fromJson({'checkedFileWrites': true});
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    final copy = await RemoteFileCopy.watch(conn, '/work/status.md', file, notices, initial);
    addTearDown(copy.stop);
    final ready = Completer<AppNotice>();
    notices.addListener(() {
      final notice = notices.entries.map((entry) => entry.value).where((notice) => notice.onUpload != null).firstOrNull;
      if (notice != null && !ready.isCompleted) ready.complete(notice);
    });

    final replacement = await File('${dir.path}/edited').writeAsString('new text');
    await replacement.rename(file.path);
    final notice = await ready.future.timeout(const Duration(seconds: 5));
    expect(writes, isEmpty);
    await notice.onUpload!();
    expect(writes.single['path'], '/work/status.md');
    expect(utf8.decode(base64Decode(writes.single['data'] as String)), 'new text');
    expect(writes.single['expectedSha256'], '0682c5f2076f099c34cfdd15a9e063849ed437a49677e6fcc5b4198c76575be5');
    expect(writes.single['uploadId'], matches(RegExp(r'^[a-f0-9]{32}$')));
  });

  testWidgets('a Markdown file link previews the file on the session server', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final reads = <String>[];
    final data = utf8.encode('Status from the remote server');
    final conn = _FnConn(key, (method, params) {
      expect(method, 'fs.read');
      reads.add((params as Map)['path'] as String);
      return {'size': data.length, 'data': base64Encode(data)};
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: PortScope(
            conn: conn,
            workingDirectory: '/remote/project',
            child: const MarkdownText('See [STATUS.md](</remote/project/Status Report.md:2#support-table>).'),
          ),
        ),
      ),
    );
    final paragraph = tester.renderObject<RenderParagraph>(find.text('See STATUS.md.', findRichText: true));
    final boxes = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 4, extentOffset: 13));
    await tester.tapAt(paragraph.localToGlobal(boxes.first.toRect().center));
    await tester.pumpAndSettle();
    expect(reads, ['/remote/project/Status Report.md']);
    expect(find.text('Status from the remote server'), findsOneWidget);
  });

  testWidgets('markdown code gives mixed-script glyphs room above and below the baseline', (tester) async {
    const inline = '원본의 `☆123`과 `かな`를 비교합니다.';
    const code = 'kana = "かな"\nmark = "☆123"\nlabel = "한글 é"';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: MarkdownText('$inline\n\n```text\n$code\n```')),
      ),
    );

    final paragraph = find.text('원본의 ☆123과 かな를 비교합니다.', findRichText: true);
    final prose = tester.widget<RichText>(paragraph);
    expect(prose.strutStyle!.height, greaterThan(1.5));
    final block = tester.widget<Text>(find.text(code));
    expect(block.style!.height, kTextHeightNone);
    expect(block.strutStyle!.forceStrutHeight, isNot(true));
    expect(tester.getSize(find.text(code)).height, greaterThanOrEqualTo(3 * 12.5 * 1.5 - 1));
    expect(tester.takeException(), isNull);
  });

  test('chat uploads convert images to lossy WebP only when enabled', () async {
    final image = img.Image(width: 32, height: 32, numChannels: 4)..clear(img.ColorRgba8(20, 80, 150, 128));
    final png = img.encodePng(image);
    final server = _UploadServer();
    final ctl = SessionController(server, 's1', null);
    addTearDown(ctl.dispose);
    final source = UploadSource.bytes('shot.png', png);

    expect(await ctl.addUploads([source]), isEmpty);
    expect(server.uploaded.takeBytes(), png);
    expect(ctl.attachments.last.$2, 'shot.png');

    expect(await ctl.addUploads([source], imagesAsWebp: true), isEmpty);
    final webp = server.uploaded.takeBytes();
    expect(sniffExtension(webp), 'webp');
    expect(latin1.decode(webp), contains('VP8 '));
    final decoded = img.decodeWebP(webp)!;
    expect([decoded.width, decoded.height, decoded.getPixel(0, 0).a], [32, 32, 128]);
    expect(ctl.attachments.last.$2, 'shot.webp');

    final text = Uint8List.fromList(utf8.encode('A document stays byte for byte the same.'));
    expect(await ctl.addUploads([UploadSource.bytes('notes.txt', text)], imagesAsWebp: true), isEmpty);
    expect(server.uploaded.takeBytes(), text);
    expect(ctl.attachments.last.$2, 'notes.txt');
  });

  test('a large pasted image uploads while the connection holds a timer', () async {
    final server = _UploadServer()..retryTimer = Timer(const Duration(minutes: 1), () {});
    addTearDown(() => server.retryTimer?.cancel());
    final ctl = SessionController(server, 's1', null);
    addTearDown(ctl.dispose);
    final bytes = Uint8List(transferPiece + 500);
    bytes.setAll(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    final upload = ctl.addUploads([UploadSource.bytes('pasted.png', bytes)]);
    // A real progress listener retains app state that cannot go to an isolate.
    final completion = Completer<void>();
    ctl.uploads.single.progress.addListener(() {
      if (ctl.uploads.single.progress.value == 1 && !completion.isCompleted) completion.complete();
    });
    expect(await upload, isEmpty);
    await completion.future.timeout(const Duration(seconds: 5));
    expect(ctl.attachments, [('test-upload', 'pasted.png')]);
    expect(server.uploaded.takeBytes(), bytes);
  });

  test('compaction summaries and command output fold into one row', () {
    var seq = 0;
    TimelineEvent ev(String kind, [String text = '']) => TimelineEvent(seq: ++seq, kind: kind, text: text);
    final items = buildItems([
      ev(EventKind.compact),
      ev(EventKind.summary, 'earlier'),
      ev(EventKind.shell, 'ls'),
      ev(EventKind.shellOutput, 'a b'),
      ev(EventKind.command, '/context'),
      ev(EventKind.commandOutput, 'usage'),
    ], {});
    expect(items.map((i) => i.runtimeType), [SummaryItem, RunItem, RunItem]);
    expect((items[1] as RunItem).output?.text, 'a b');
    expect((items[2] as RunItem).shell, isFalse);
  });

  test('the goal follows its checks and shows them in the timeline', () {
    var seq = 0;
    TimelineEvent goal(String text, String status, [String? reason]) =>
        TimelineEvent(seq: ++seq, kind: EventKind.goal, text: text, input: {'status': status, 'reason': ?reason});
    final evs = [
      goal('old', 'set'),
      goal('old', 'cleared'),
      goal('tests pass', 'set'),
      goal('tests pass', 'checked', '2 fail'),
      goal('tests pass', 'checked', '1 fails'),
    ];
    var g = Goal.latest(evs)!;
    expect((g.condition, g.active, g.checks, g.reason), ('tests pass', true, 2, '1 fails'));
    expect(buildItems(evs, {}).map((i) => (i as NoteItem).text), [
      '목표 설정: old',
      '목표 해제: old',
      '목표 설정: tests pass',
      '목표 미달성 · 계속 진행',
      '목표 미달성 · 계속 진행',
    ]);
    g = Goal.latest([...evs, goal('tests pass', 'met', 'all pass')])!;
    expect((g.active, g.status, g.reason), (false, 'met', 'all pass'));
    expect(Goal.latest(const []), isNull);
  });

  test('a paused (Codex) goal stops, and goes on as the same goal when it resumes', () {
    var seq = 0;
    TimelineEvent goal(String status, [String? reason]) => TimelineEvent(
      seq: ++seq,
      kind: EventKind.goal,
      text: 'port to android',
      time: DateTime(2026, 12, 1, 10, seq),
      input: {'status': status, 'reason': ?reason},
    );
    final evs = [goal('set'), goal('paused', 'out of budget')];
    var g = Goal.latest(evs)!;
    expect((g.active, g.status, g.reason, g.endedAt), (false, 'paused', 'out of budget', DateTime(2026, 12, 1, 10, 2)));
    expect(buildItems(evs, {}).map((i) => (i as NoteItem).text), [
      '목표 설정: port to android',
      '목표 일시 중지: port to android',
    ]);
    g = Goal.latest([...evs, goal('set')])!;
    expect((g.active, g.status, g.reason, g.endedAt, g.setAt), (true, 'set', null, null, DateTime(2026, 12, 1, 10, 1)));
  });

  group('PairLink', () {
    test('parses the link sailboat prints', () {
      final key = base64Url.encode(List.filled(32, 7)).replaceAll('=', '');
      final l = PairLink.parse(
        'rcl://pair?c=ABCDEFGHJK&id=abc&k=$key&n=box&u=https%3A%2F%2Fa-b.trycloudflare.com&r=https%3A%2F%2Fr.example',
      );
      expect(l.url, 'https://a-b.trycloudflare.com');
      expect(l.code, 'ABCDEFGHJK');
      expect(l.serverKey, hasLength(32));
      expect(l.rendezvous, 'https://r.example');
    });
    test('rejects other links', () {
      expect(() => PairLink.parse('https://example.com'), throwsFormatException);
      expect(() => PairLink.parse('rcl://pair?u=x&k=short'), throwsFormatException);
    });
  });

  group('timeline', () {
    test('pairs tool calls with their results', () {
      final events = [
        ev(1, EventKind.user, text: 'hi'),
        ev(2, EventKind.toolUse, id: 't1', name: 'Bash', input: {'command': 'ls'}),
        ev(3, EventKind.toolResult, id: 't1', text: 'a\nb'),
        ev(4, EventKind.toolResult, id: 'orphan', text: 'x'),
        ev(5, EventKind.assistantText, text: 'done'),
      ];
      final results = {
        for (final e in events)
          if (e.kind == EventKind.toolResult) e.toolUseId!: e,
      };
      final items = buildItems(events, results);
      expect(items.map((i) => i.runtimeType.toString()), ['UserItem', 'ToolItem', 'ToolItem', 'TextItem']);
      final tool = items[1] as ToolItem;
      expect(tool.result?.text, 'a\nb');
      expect((items[2] as ToolItem).use, isNull);
    });

    test('summarises tools', () {
      expect(toolSummary('Bash', {'command': 'go test ./...', 'description': 'Run tests'}), 'go test ./...');
      expect(toolSummary('Edit', {'file_path': '/a/b/c/d/e.go'}), '…/c/d/e.go');
      expect(toolSummary('Grep', {'pattern': 'TODO'}), '"TODO"');
    });

    testWidgets('renders every kind of item', (tester) async {
      final events = [
        ev(1, EventKind.user, text: 'fix it'),
        ev(
          2,
          EventKind.toolUse,
          id: 'e',
          name: 'Edit',
          input: {'file_path': '/x.go', 'old_string': 'a\nb', 'new_string': 'a\nc'},
        ),
        ev(3, EventKind.toolResult, id: 'e', text: 'ok'),
        ev(4, EventKind.assistantText, text: 'Done **now**'),
        ev(5, EventKind.interrupted, text: 'Request interrupted by user'),
        ev(6, EventKind.command, text: '/compact'),
        ev(7, EventKind.commandOutput, text: 'Compacted'),
      ];
      final results = {'e': events[2]};
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(body: ListView(children: [for (final i in buildItems(events, results)) TimelineTile(i)])),
        ),
      );
      expect(find.text('fix it'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('- b'), findsOneWidget);
      expect(find.text('+ c'), findsOneWidget);
      expect(find.text('중단됨'), findsOneWidget);
      expect(find.text('/compact'), findsOneWidget);
    });
  });

  group('permissions', () {
    test('labels suggestions', () {
      expect(suggestionLabel({'type': 'setMode', 'mode': 'acceptEdits'}), '허용하고 이후 편집 자동 허용');
      expect(
        suggestionLabel({
          'type': 'addRules',
          'destination': 'localSettings',
          'rules': [
            {'toolName': 'Bash', 'ruleContent': 'npm test:*'},
          ],
        }),
        '항상 허용: Bash(npm test:*)',
      );
    });

    testWidgets('shows a question form and a tool request', (tester) async {
      final conn = await tester.runAsync(fakeConn);
      final ctl = SessionController(conn!, 's', null);
      final q = PermissionRequest(
        sessionId: 's',
        requestId: 'r1',
        kind: 'question',
        toolName: 'AskUserQuestion',
        input: {
          'questions': [
            {
              'question': 'Pick a fruit',
              'header': 'Fruit',
              'multiSelect': false,
              'options': [
                {'label': 'Apple', 'description': 'red'},
                {'label': 'Banana', 'description': 'yellow'},
              ],
            },
          ],
        },
      );
      final t = PermissionRequest(
        sessionId: 's',
        requestId: 'r2',
        kind: 'tool',
        toolName: 'Bash',
        input: {'command': 'rm -rf build'},
        suggestions: [
          {'type': 'setMode', 'mode': 'acceptEdits'},
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: ListView(
              children: [
                PermissionCard(ctl: ctl, req: q),
                PermissionCard(ctl: ctl, req: t),
              ],
            ),
          ),
        ),
      );
      expect(find.text('Pick a fruit'), findsOneWidget);
      expect(find.text('Apple'), findsOneWidget);
      expect(find.text('Bash 실행을 허용할까요?'), findsOneWidget);
      expect(find.text(r'$ rm -rf build'), findsOneWidget);
      expect(find.text('허용하고 이후 편집 자동 허용'), findsOneWidget);
      // The answer button only enables once something is picked.
      final answer = find.widgetWithText(FilledButton, '답하기');
      expect(tester.widget<FilledButton>(answer).onPressed, isNull);
      await tester.tap(find.text('Banana'));
      await tester.pump();
      expect(tester.widget<FilledButton>(answer).onPressed, isNotNull);
    });
  });

  test('terminal output split inside a UTF-8 character decodes correctly', () async {
    final ctl = SessionController(await fakeConn(), 's', null);
    final bytes = utf8.encode('안녕 ✓');
    ctl.onTerminalData(TerminalData(sessionId: 's', data: Uint8List.fromList(bytes.sublist(0, 2)), reset: true));
    ctl.onTerminalData(TerminalData(sessionId: 's', data: Uint8List.fromList(bytes.sublist(2)), reset: false));
    final line = ctl.terminal.buffer.lines[0].toString().trim();
    expect(line.replaceAll(' ', ''), '안녕✓');
  });

  test('terminal output sent again after attaching anew is drawn once', () async {
    final ctl = SessionController(await fakeConn(), 's', null);
    void data(String s, int end, {bool reset = false}) => ctl.onTerminalData(
      TerminalData(sessionId: 's', data: Uint8List.fromList(utf8.encode(s)), reset: reset, generation: 'g', offset: end),
    );
    data('abc', 3, reset: true);
    data('def', 6);
    data('def', 6);
    data('efgh', 8);
    data('ij', 10);
    expect(ctl.terminal.buffer.lines[0].toString().trim(), 'abcdefghij');
  });

  test('a reset leaves nothing of the last program on', () async {
    final ctl = SessionController(await fakeConn(), 's', null);
    void data(String s, {bool reset = false}) =>
        ctl.onTerminalData(TerminalData(sessionId: 's', data: Uint8List.fromList(utf8.encode(s)), reset: reset));
    data('old\x1b[?1049h\x1b[?1003h\x1b[3;5r\x1b[41mold\x1b]0;cut sho', reset: true);
    data('new\x1b[5Hrow five', reset: true);
    final t = ctl.terminal;
    expect(t.isUsingAltBuffer, isFalse);
    expect(t.reportsDrags, isFalse);
    expect(t.buffer.marginBottom, t.viewHeight - 1);
    expect(t.buffer.lines[0].toString().trim(), 'new');
    expect(t.buffer.lines[0].getBackground(0), 0);
    expect(t.buffer.lines[4].toString().trim(), 'row five');
  });

  test('a size that came back while not attached still has the program repaint', () async {
    final calls = <String>[];
    var gate = Completer<void>()..complete();
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      calls.add('$method${(params as Map)['redraw'] == true ? ' redraw' : ''}');
      return method == 'terminal.attach' ? gate.future.then((_) => {}) : {};
    });
    final ctl = SessionController(conn, 's', null);
    final t = ctl.terminal..resize(100, 40);
    await ctl.attachTerminal();
    await ctl.detachTerminal();
    await ctl.attachTerminal();
    expect(calls, ['terminal.attach redraw', 'terminal.detach', 'terminal.attach']);
    await ctl.detachTerminal();
    calls.clear();
    t
      ..resize(100, 5)
      ..resize(100, 40);
    gate = Completer<void>();
    final attached = ctl.attachTerminal();
    t
      ..resize(100, 5)
      ..resize(100, 40);
    gate.complete();
    await attached;
    await pumpEventQueue();
    expect(calls, ['terminal.attach redraw', 'terminal.resize redraw']);
  });

  test('session controller orders and de-duplicates events', () async {
    final ctl = SessionController(await fakeConn(), 's', null);
    ctl.addEvents([ev(1, EventKind.user, text: 'a'), ev(2, EventKind.assistantText, text: 'b')]);
    ctl.addEvents([ev(2, EventKind.assistantText, text: 'b'), ev(3, EventKind.toolResult, id: 't', text: 'r')]);
    expect(ctl.events.map((e) => e.seq), [1, 2, 3]);
    expect(ctl.results['t']?.text, 'r');
  });

  test('private CSI sequences do not turn on underline, even split across chunks', () async {
    final ctl = SessionController(await fakeConn(), 's', null);
    final data = utf8.encode('\x1b[>4;2mplain');
    ctl.onTerminalData(TerminalData(sessionId: 's', data: Uint8List.fromList(data.sublist(0, 3)), reset: true));
    ctl.onTerminalData(TerminalData(sessionId: 's', data: Uint8List.fromList(data.sublist(3)), reset: false));
    final cell = ctl.terminal.buffer.lines[0];
    expect(cell.toString().trim(), 'plain');
    expect(cell.getAttributes(0) & 0x7fff, 0, reason: 'no underline or dim on the first cell');
  });

  test('a goal set before the first page still counts, until older events bring it', () async {
    final conn = _SlowConn(await DhKeyPair.generate());
    final ctl = SessionController(conn, 's', null);
    final sync = ctl.resync();
    conn.reply.complete({
      'session': {'id': 's', 'state': 'working', 'transcriptId': 's'},
      'events': [
        {'seq': 500, 'kind': 'user', 'text': 'go on'},
      ],
      'goals': [
        {
          'seq': 3,
          'kind': 'goal',
          'text': 'Ship it',
          'input': {'status': 'set'},
        },
      ],
    });
    await sync;
    expect(ctl.events.map((e) => e.seq), [500], reason: 'not part of the page');
    expect(Goal.latest(ctl.goalEvents)?.condition, 'Ship it');
    // Paged in, it is counted once.
    ctl.events.insert(0, ev(3, EventKind.goal, text: 'Ship it', input: {'status': 'set'}));
    expect(ctl.goalEvents.where((e) => e.kind == EventKind.goal).length, 1);
  });

  test("a file is read for the session it was linked from, so a guest with full access may read it", () async {
    final asked = <Object?>[];
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      if (method == 'fs.read') {
        asked.add(params);
        return {'data': base64Encode(utf8.encode('hi')), 'size': 2};
      }
      return {};
    });
    final ctl = SessionController(conn, 's9', null);
    addTearDown(ctl.dispose);
    expect(utf8.decode(await ctl.readPath('/tmp/a.png', 'u1')), 'hi');
    expect(utf8.decode(await conn.readFile('/tmp/b.txt', session: 's9')), 'hi');
    expect(asked.map((p) => (p as Map)['sessionId']), ['s9', 's9']);
  });

  test('live events arriving before the subscribe reply do not hide older ones', () async {
    final conn = _SlowConn(await DhKeyPair.generate());
    final ctl = SessionController(conn, 's', null);
    final sync = ctl.resync();
    // The reply is still pending when a newer event is pushed.
    ctl.addEvents([ev(3, EventKind.assistantText, text: 'c')]);
    conn.reply.complete({
      'session': {'id': 's', 'state': 'working', 'transcriptId': 's'},
      'events': [
        {'seq': 1, 'kind': 'user', 'text': 'a'},
        {'seq': 2, 'kind': 'assistant_text', 'text': 'b'},
      ],
    });
    await sync;
    expect(ctl.events.map((e) => e.seq), [1, 2, 3]);
  });

  test('a resync asked for while one runs is done after it, not dropped', () async {
    final conn = _LinkConn(await DhKeyPair.generate());
    final ctl = SessionController(conn, 's', null);
    final first = ctl.resync();
    expect(conn.calls, hasLength(1));
    // Asked again before the first reply (a gap seen, a reconnect on the
    // same link): it waits for the first rather than being lost.
    final second = ctl.resync();
    expect(conn.calls, hasLength(1));
    conn.calls[0].reply.complete(_snapshot([1, 2]));
    await first;
    await second;
    await pumpEventQueue();
    expect(conn.calls, hasLength(2));
    expect(conn.calls[1].params['sinceSeq'], 2);
    conn.calls[1].reply.complete(_snapshot([3]));
    await pumpEventQueue();
    expect(ctl.events.map((e) => e.seq), [1, 2, 3]);
  });

  test('a resync on a new connection is not held up by one stuck on the old', () async {
    final conn = _LinkConn(await DhKeyPair.generate());
    final ctl = SessionController(conn, 's', null);
    unawaited(ctl.resync());
    // The connection is replaced while the subscribe's reply is awaited.
    conn.currentLink = Object();
    unawaited(ctl.resync());
    expect(conn.calls, hasLength(2), reason: 'subscribed again on the new connection');
    conn.calls[1].reply.complete(_snapshot([1, 2, 3]));
    await pumpEventQueue();
    expect(ctl.events.map((e) => e.seq), [1, 2, 3]);
    // Live events go on arriving, not held back by the stuck call.
    ctl.addEvents([ev(4, EventKind.assistantText, text: 'd')]);
    expect(ctl.events.map((e) => e.seq), [1, 2, 3, 4]);
    // The old reply, coming at last, changes nothing.
    conn.calls[0].reply.complete(_snapshot([1]));
    await pumpEventQueue();
    expect(ctl.events.map((e) => e.seq), [1, 2, 3, 4]);
    expect(conn.calls, hasLength(2));
  });

  testWidgets('zoom lays out a smaller window and maps taps and menus into it', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Size? seen;
    var tapped = false;
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Zoom(zoom: 2, child: child!),
        home: Builder(
          builder: (context) {
            ctx = context;
            seen = MediaQuery.sizeOf(context);
            return Stack(
              children: [
                Positioned(
                  left: 50,
                  top: 50,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => tapped = true,
                    child: const SizedBox(width: 10, height: 10),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    expect(seen, const Size(400, 300));
    await tester.tapAt(const Offset(110, 110)); // (55, 55) before zooming
    expect(tapped, isTrue);
    final r = menuAt(ctx, const Offset(200, 100));
    expect((r.left, r.top), (100.0, 50.0));
  });

  test('pasted text splits out of a prompt', () {
    expect(splitPasted('look at this\n<pasted_content id="9eb5">\nline 1\nline 2\n</pasted_content>\nthanks'), [
      ('look at this', false),
      ('line 1\nline 2', true),
      ('thanks', false),
    ]);
    expect(splitPasted('plain'), [('plain', false)]);
  });

  test('files go up and come down in pieces', () async {
    final stored = BytesBuilder();
    var calls = 0;
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      calls++;
      final p = params as Map;
      if (method == 'fs.write') {
        expect(p['offset'], stored.length);
        stored.add(base64Decode(p['data'] as String));
        return {'path': p['path'], 'size': stored.length};
      }
      final all = stored.toBytes();
      final off = p['offset'] as int;
      final end = off + (4 << 20) < all.length ? off + (4 << 20) : all.length;
      return {'data': base64Encode(all.sublist(off, end)), 'size': all.length};
    });
    final data = Uint8List.fromList(List.generate(transferPiece * 2 + 5, (i) => i % 251));
    await conn.writeFile('/p/a.bin', UploadSource.bytes('a.bin', data));
    expect(calls, greaterThanOrEqualTo(3));
    final back = await conn.readFile('/p/a.bin');
    expect(back, data);

    stored.clear();
    await conn.writeFile('/p/empty', UploadSource.bytes('empty', Uint8List(0)));
    expect(await conn.readFile('/p/empty'), isEmpty);
  });

  test('"@" asks the server for matching paths', () async {
    final asked = <Map>[];
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      asked.add({'method': method, ...params as Map});
      return [
        {'path': 'server/', 'dir': true},
        {'path': 'server/main.go'},
      ];
    });
    expect(await conn.controller('s').completeFiles('ser'), ['server/', 'server/main.go']);
    expect(asked.single, {'method': 'fs.complete', 'sessionId': 's', 'query': 'ser'});
  });

  testWidgets('another device pairs from a QR code the server makes', (tester) async {
    final asked = <Object?>[];
    final conn = (await tester.runAsync(
      () async => _FnConn(await DhKeyPair.generate(), (method, params) {
        expect(method, 'server.pair');
        asked.add(params);
        return {
          'uri': 'rcl://pair?u=https%3A%2F%2Fa.trycloudflare.com&c=ABCDEFGHJK',
          'code': 'ABCDEFGHJK',
          'url': 'https://a.trycloudflare.com',
          'expires': DateTime.now().add(const Duration(minutes: 10)).toUtc().toIso8601String(),
        };
      }),
    ))!;
    conn
      ..status = LinkStatus.connected
      ..info = ServerInfo(
        version: 't',
        protocolVersion: 1,
        hostname: 'h',
        publicUrl: 'https://a.trycloudflare.com',
        deviceId: 'd',
        home: '/h',
        projectsDir: '/p',
        pushEnabled: false,
      );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: ShareServerScreen(conn: conn),
      ),
    );
    await tester.pump();
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.textContaining('rcl://pair?'), findsOneWidget);
    expect(find.textContaining('한 대만'), findsOneWidget);
    expect(asked.single, {'uses': 1, 'ttlSec': 600});
    await tester.tap(find.text('여러 기기에 쓰기'));
    await tester.pump();
    await tester.pump();
    expect(asked.last, {'uses': 10, 'ttlSec': 3600});
    expect(find.textContaining('10대까지 ·'), findsOneWidget);

    // A server only reachable from its own computer cannot pair others.
    conn.info = ServerInfo(
      version: 't',
      protocolVersion: 1,
      hostname: 'h',
      publicUrl: 'http://127.0.0.1:7878',
      deviceId: 'd',
      home: '/h',
      projectsDir: '/p',
      pushEnabled: false,
    );
    await tester.tap(find.text('새 링크'));
    await tester.pump();
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('자기 컴퓨터에서만'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('an attachment goes up in pieces, streamed from disk', () async {
    final dir = await Directory.systemTemp.createTemp('up');
    final file = File('${dir.path}/big.bin');
    final data = Uint8List.fromList(List.generate(transferPiece * 2 + 7, (i) => i % 253));
    await file.writeAsBytes(data);
    final stored = BytesBuilder();
    final sent = <Map>[];
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      final p = params as Map;
      expect(method, 'upload.put');
      expect(p['offset'] ?? 0, stored.length);
      sent.add({...p}..remove('data'));
      stored.add(base64Decode(p['data'] as String));
      return {'id': p['id'] ?? 'ab12-big.bin', 'path': '/u/ab12-big.bin'};
    });
    final steps = <double>[];
    final id = await conn.controller('s').upload(UploadSource.file(file.path), progress: steps.add);
    expect(id, 'ab12-big.bin');
    expect(stored.toBytes(), data);
    expect(sent, hasLength(greaterThanOrEqualTo(3)));
    expect(sent.first, {
      'sessionId': 's',
      'name': 'big.bin',
      'startId': matches(RegExp(r'^[0-9a-f]{32}$')),
      'more': true,
    });
    expect(sent[1]['offset'], firstPiece);
    expect(sent.skip(1).map((p) => p['id']), everyElement('ab12-big.bin'));
    expect(sent.take(sent.length - 1).map((p) => p['more']), everyElement(true));
    expect(sent.last.containsKey('more'), isFalse);
    expect(steps.last, 1);
    await dir.delete(recursive: true);
  });

  testWidgets('a slow transfer shows its progress in a toast at the top until it ends', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    final ctx = tester.element(find.byType(SizedBox).last);
    final gate = Completer<void>();
    late void Function(TransferProgress) report;
    final run = withProgressToast(ctx, 'big.bin 올리는 중', (p) {
      report = p;
      return gate.future;
    });
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('big.bin 올리는 중'), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('big.bin 올리는 중'), findsOneWidget);
    // At the top: a snack bar at the bottom lay over the composer.
    expect(find.byType(SnackBar), findsNothing);
    final screen = tester.getSize(find.byType(MaterialApp));
    expect(tester.getRect(find.byType(ProgressToast)).bottom, lessThan(screen.height / 3));
    report(TransferProgress(42 << 20, 100 << 20, speed: 2.5 * (1 << 20)));
    await tester.pump();
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('42.0 MB / 100.0 MB · 2.5 MB/s'), findsOneWidget);
    // No notification center to keep it: it stays up for as long as it takes.
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('big.bin 올리는 중'), findsOneWidget);
    gate.complete();
    await run;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.text('big.bin 올리는 중'), findsNothing);

    // A quick one never shows.
    await withProgressToast(ctx, 'small', (_) async {});
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('small'), findsNothing);
  });

  testWidgets('with a notification center the progress toast leaves and the progress stays there', (tester) async {
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            appBar: AppBar(actions: [NotificationCenterButton(notices: notices)]),
            body: const SizedBox.expand(),
          ),
        ),
      ),
    );
    final ctx = tester.element(find.byType(SizedBox).last);
    final gate = Completer<void>();
    late void Function(TransferProgress) report;
    final run = withProgressToast(ctx, 'big.bin 내려받는 중', (p) {
      report = p;
      return gate.future;
    });
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ProgressToast), findsOneWidget);
    expect(notices.unread, 1);
    // Under the header, whose bell stays in reach.
    expect(
      tester.getRect(find.byType(ProgressToast)).top,
      greaterThan(tester.getRect(find.byType(AppBar)).bottom),
    );

    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ProgressToast), findsNothing);
    expect(notices.entries.single.value.text, 'big.bin 내려받는 중');

    report(TransferProgress(42 << 20, 100 << 20, speed: 2.5 * (1 << 20)));
    await tester.tap(find.byTooltip('알림 센터'));
    await tester.pumpAndSettle();
    expect(find.text('big.bin 내려받는 중'), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('42.0 MB / 100.0 MB · 2.5 MB/s'), findsOneWidget);
    report(TransferProgress(90, 100));
    await tester.pump();
    expect(find.text('90%'), findsOneWidget);

    gate.complete();
    await run;
    await tester.pumpAndSettle();
    expect(notices.entries, isEmpty);
    expect(find.text('알림이 없습니다'), findsOneWidget);
  });

  testWidgets('a progress toast goes at a tap, and when the transfer ends first', (tester) async {
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: const Scaffold(body: SizedBox.expand()),
        ),
      ),
    );
    final ctx = tester.element(find.byType(SizedBox).last);
    var gate = Completer<void>();
    var run = withProgressToast(ctx, 'a.bin 내려받는 중', (_) => gate.future);
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byType(ProgressToast));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ProgressToast), findsNothing);
    expect(notices.entries, hasLength(1));
    gate.complete();
    await run;
    expect(notices.entries, isEmpty);

    gate = Completer<void>();
    run = withProgressToast(ctx, 'b.bin 내려받는 중', (_) => gate.future);
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ProgressToast), findsOneWidget);
    gate.complete();
    await run;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ProgressToast), findsNothing);
    expect(notices.entries, isEmpty);
  });

  test('a server remembers the session last shown, and its layout', () async {
    final conn = _FnConn(await DhKeyPair.generate(), (_, _) => null);
    conn.rememberSession('s1');
    conn.rememberSession(null);
    expect(conn.profile.lastSession, 's1');
    final back = ServerProfile.fromJson(jsonDecode(jsonEncode(conn.profile.toJson())) as Map<String, dynamic>);
    expect(back.lastSession, 's1');
    expect(ServerProfile.fromJson(const {'serverId': 'y', 'url': 'u', 'serverKey': ''}).lastSession, isNull);
    final layout = (conn.layout ??= PaneLayout()) as PaneLayout..open('s1');
    expect((conn.layout! as PaneLayout).tabs, ['s1']);
    expect(identical(conn.layout, layout), isTrue);
  });

  test('projects order by their most recently active session', () async {
    final conn = _FnConn(await DhKeyPair.generate(), (_, _) => null);
    Project pr(String id, String created) => Project.fromJson({'id': id, 'createdAt': created});
    conn.projects = [pr('a', '2026-01-01T00:00:00Z'), pr('b', '2026-01-02T00:00:00Z'), pr('c', '2026-01-03T00:00:00Z')];
    void session(String id, String project, String active, {bool archived = false}) =>
        conn.sessions[id] = SessionInfo.fromJson({
          'id': id,
          'projectId': project,
          'state': 'idle',
          'lastActiveAt': active,
          'archived': archived,
        });
    session('1', 'a', '2026-02-01T00:00:00Z');
    session('2', 'b', '2026-01-10T00:00:00Z');
    session('3', 'b', '2026-03-01T00:00:00Z', archived: true); // archived: does not count
    expect(conn.projectsByActivity.map((p) => p.id), ['a', 'b', 'c']);
    session('4', 'b', '2026-02-02T00:00:00Z');
    expect(conn.projectsByActivity.map((p) => p.id), ['b', 'a', 'c']);
  });

  test('a forwarded port carries a request and its response through the connection', () async {
    // The "server's" dev server.
    final dev = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dev.listen(
      (r) => r.response
        ..write('hello ${r.uri.path}')
        ..close(),
    );
    // Stands in for sailboat: port.open dials it, data comes back as pushes.
    late PortForwarder fw;
    final socks = <String, Socket>{};
    var n = 0;
    fw = PortForwarder((method, [params]) async {
      final m = params as Map;
      switch (method) {
        case 'port.open':
          final id = 'p${++n}';
          final s = await Socket.connect(InternetAddress.loopbackIPv4, m['port'] as int);
          socks[id] = s;
          s.listen((d) => fw.onData(id, d), onDone: () => fw.onClosed(id));
          return {'stream': id};
        case 'port.write':
          socks[m['stream']]!.add(base64Decode(m['data'] as String));
        case 'port.close':
          socks.remove(m['stream'])?.destroy();
      }
      return {};
    });
    final local = await fw.forward(dev.port);
    // A raw socket: tests replace HttpClient with a fake.
    final c = await Socket.connect(InternetAddress.loopbackIPv4, local);
    c.write('GET /app HTTP/1.0\r\n\r\n');
    final reply = await utf8.decoder.bind(c).join();
    expect(reply, startsWith('HTTP/1.0 200'));
    expect(reply, endsWith('hello /app'));
    expect(fw.forwards.keys, [dev.port]);
    await fw.stop(dev.port);
    c.destroy();
    await dev.close(force: true);
  });

  test('panes split, take tabs, and fold back when emptied', () {
    final l = PaneLayout()
      ..open('a')
      ..open('b');
    final first = l.focused;
    // Splitting right moves the tab over; the new pane is focused.
    final right = l.split(first, SplitSide.right, move: 'b')!;
    expect(first.tabs, ['a']);
    expect(right.tabs, ['b']);
    expect(l.focused, right);
    // A pane with its only tab cannot be split off that tab.
    expect(l.split(first, SplitSide.down, move: 'a'), isNull);
    // Opening a session already shown focuses its pane instead.
    l.open('a');
    expect(l.focused, first);
    l.open('c');
    expect(first.tabs, ['a', 'c']);
    // Down from the right pane nests a vertical split there.
    final below = l.split(right, SplitSide.down)!;
    expect(below.tabs, isEmpty);
    l.open('d');
    expect(l.tabs, ['a', 'c', 'b', 'd']);
    expect(((l.root as PaneSplit).children[1] as PaneSplit).axis, Axis.vertical);
    // Another split to the right joins the top row rather than nesting.
    l.split(first, SplitSide.right, move: 'c');
    expect((l.root as PaneSplit).children.length, 3);
    // Moving the last tab out of a pane closes it; one pane leaves no split.
    l.move('d', right);
    expect(l.groups.length, 3);
    l.retain((id) => id == 'a' || id == 'b');
    l.close('b');
    expect(l.isSplit, isFalse);
    expect(l.tabs, ['a']);
    expect(l.focused, l.root);
  });

  test('a tab dropped near an edge splits there', () {
    const size = Size(400, 300);
    expect(dropSide(size, const Offset(20, 150)), SplitSide.left);
    expect(dropSide(size, const Offset(390, 150)), SplitSide.right);
    expect(dropSide(size, const Offset(200, 290)), SplitSide.down);
    expect(dropSide(size, const Offset(200, 150)), isNull);
  });

  testWidgets('a split divider drags, never squeezing a pane too small', (tester) async {
    final l = PaneLayout()..open('a');
    l.split(l.focused, SplitSide.right);
    await tester.binding.setSurfaceSize(const Size(1000, 600));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 805, // two panes of 400 and a 5px divider
            height: 300,
            child: StatefulBuilder(
              builder: (context, setState) => SplitPanes(
                layout: l,
                group: (_, g) => ColoredBox(key: ValueKey(g), color: Colors.black),
                onChanged: () => setState(() {}),
              ),
            ),
          ),
        ),
      ),
    );
    final left = find.byKey(ValueKey(l.groups.first));
    expect(tester.getSize(left).width, closeTo(400, 1));
    // Past the drag slop first, then measured moves.
    final g = await tester.startGesture(tester.getCenter(find.byType(PaneResizer)));
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    final start = tester.getSize(left).width;
    await g.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(left).width, closeTo(start + 100, 1));
    await g.moveBy(const Offset(1000, 0));
    await tester.pump();
    expect(tester.getSize(left).width, closeTo(800 - 260, 1));
    await g.up();
    await tester.pump(kDoubleTapTimeout); // the divider also listens for double-clicks
    await tester.binding.setSurfaceSize(null);
  });

  test('/clear switching to a new transcript replaces the timeline', () async {
    var transcript = 'old';
    var events = [
      {'seq': 1, 'kind': 'user', 'text': 'a'},
      {'seq': 2, 'kind': 'assistant_text', 'text': 'b'},
    ];
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      final since = (params as Map)['sinceSeq'] as int;
      return {
        'session': {'id': 's', 'state': 'idle', 'transcriptId': transcript},
        'events': events.where((e) => (e['seq'] as int) > since).toList(),
      };
    });
    final ctl = SessionController(conn, 's', null);
    await ctl.resync();
    expect(ctl.events.map((e) => e.text), ['a', 'b']);

    transcript = 'new';
    events = [
      {'seq': 1, 'kind': 'user', 'text': 'c'},
    ];
    ctl.addEvents([ev(1, EventKind.user, text: 'c')]); // dropped: seq 1 looks old
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle', 'transcriptId': 'new'}));
    await pumpEventQueue();
    expect(ctl.events.map((e) => e.text), ['c']);
  });

  test('a Codex rewind after its rollout was found replaces the timeline', () async {
    // Subscribed before Codex wrote its rollout: no transcript yet.
    var transcript = '';
    var events = <Map<String, dynamic>>[];
    var subscribes = 0;
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      subscribes++;
      final since = (params as Map)['sinceSeq'] as int;
      return {
        'session': {'id': 's', 'state': 'idle', 'agent': 'codex', 'transcriptId': transcript},
        'events': events.where((e) => (e['seq'] as int) > since).toList(),
      };
    });
    final ctl = SessionController(conn, 's', null);
    await ctl.resync();
    expect(subscribes, 1);

    // The rollout is found: its events stream in from 1, no refetch.
    transcript = 'rollout-a.jsonl';
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle', 'agent': 'codex', 'transcriptId': transcript}));
    ctl.addEvents([ev(1, EventKind.user, text: 'one'), ev(2, EventKind.user, text: 'two')]);
    await pumpEventQueue();
    expect(subscribes, 1);
    expect(ctl.events.map((e) => e.text), ['one', 'two']);

    // Rewound: Codex goes on in a segment, numbered from 1 again.
    transcript = 'rollout-b.jsonl';
    events = [
      {'seq': 1, 'kind': 'user', 'text': 'one'},
      {'seq': 2, 'kind': 'user', 'text': 'three'},
    ];
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle', 'agent': 'codex', 'transcriptId': transcript}));
    await pumpEventQueue();
    expect(ctl.events.map((e) => e.text), ['one', 'three']);
  });

  testWidgets('a wait with nothing to answer in the app points at the terminal', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    {
      final conn = _FnConn(key, (_, _) => null);
      final ctl = SessionController(conn, 's', null);
      SessionInfo info(String state, [List<Map<String, dynamic>> pending = const []]) =>
          SessionInfo.fromJson({'id': 's', 'state': state, 'pending': pending});

      // An app request answered: the state update lags behind a moment.
      ctl.updateInfo(
        info('waiting', [
          {'sessionId': 's', 'requestId': 'r', 'kind': 'tool'},
        ]),
      );
      ctl.removePending('r');
      await tester.pump(const Duration(milliseconds: 500));
      ctl.updateInfo(info('working'));
      await tester.pump(const Duration(seconds: 3));
      expect(ctl.terminalPrompt, isFalse);

      // The request went to the terminal.
      ctl.updateInfo(info('waiting'));
      expect(ctl.terminalPrompt, isFalse);
      await tester.pump(const Duration(seconds: 2));
      expect(ctl.terminalPrompt, isTrue);
      ctl.updateInfo(info('working'));
      expect(ctl.terminalPrompt, isFalse);
    }
  });

  testWidgets('a menu shown only in the terminal is answered from a card', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <Map>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'permission.respond') calls.add(params as Map);
      return {};
    });
    final ctl = SessionController(conn, 's', null);
    final req = PermissionRequest.fromJson({
      'sessionId': 's',
      'requestId': 'm1',
      'kind': 'menu',
      'input': {
        'title': 'Select model',
        'body': 'Your pick becomes the default.',
        'selected': 2,
        'more': '… +3 models',
        'options': [
          {'number': 1, 'label': 'Default (recommended)', 'description': 'Opus 5.5'},
          {'number': 2, 'label': 'Opus 5.5 ✔'},
          {'number': 3, 'label': 'Fable 5.1', 'description': 'For your toughest challenges'},
        ],
      },
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: PermissionCard(ctl: ctl, req: req),
        ),
      ),
    );
    expect(find.text('Select model'), findsOneWidget);
    expect(find.text('For your toughest challenges'), findsOneWidget);
    await tester.tap(find.text('Fable 5.1'));
    await tester.pump();
    expect(calls.single, containsPair('option', 3));
    expect(calls.single, containsPair('behavior', 'allow'));
    await tester.tap(find.text('취소 (Esc)'));
    await tester.pump();
    expect(calls.last, containsPair('behavior', 'deny'));
    expect(calls.last.containsKey('option'), isFalse);
  });

  testWidgets('a toast with an action still goes away, or is closed when answered', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    showToast(ctx, 'waiting', actionLabel: '열기', onAction: () {});
    await tester.pump(const Duration(milliseconds: 500));
    // With an action, Flutter would keep it up until dismissed.
    expect(tester.widget<SnackBar>(find.byType(SnackBar)).persist, isFalse);

    final toast = showToast(ctx, 'again', actionLabel: '열기', onAction: () {});
    await tester.pump(const Duration(milliseconds: 500));
    toast!.close();
    await tester.pumpAndSettle();
    expect(find.text('again'), findsNothing);
  });

  test('a "!" command shows while it runs, before the transcript has it', () {
    final evs = [TimelineEvent(seq: 4, kind: EventKind.user, text: 'hi')];
    final items = buildItems(evs, const {}, shell: 'sleep 5');
    final run = items.last as RunItem;
    expect((run.running, run.shell, run.e.text, run.seq), (true, true, 'sleep 5', 5));
    expect(buildItems(evs, const {}, shell: 'sleep 5', running: false).whereType<RunItem>(), isEmpty);
    final info = SessionInfo.fromJson({
      'id': 's',
      'shell': {'command': 'ls', 'startedAt': '2026-11-01T00:00:00Z'},
    });
    expect(info.shell, 'ls');
  });

  testWidgets('files dropped from the desktop arrive, unless a page covers the target', (tester) async {
    final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('drop')))!;
    final file = File('${dir.path}/notes.txt');
    await tester.runAsync(() => file.writeAsString('hello'));
    final got = <UploadSource>[];
    final folders = <String>[];
    final sub = Directory('${dir.path}/sub');
    await tester.runAsync(() => sub.create());
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: FileDropZone(
            label: '놓으면 첨부',
            onFiles: got.addAll,
            onFolders: folders.addAll,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    Future<void> platform(String method, Object args) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'desktop_drop',
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
    await platform('entered', [100.0, 100.0]);
    await platform('updated', [110.0, 100.0]);
    await tester.pump();
    expect(find.text('놓으면 첨부'), findsOneWidget);
    await platform('performOperation_macos', [
      {'path': file.path},
      {'path': sub.path, 'isDirectory': true},
    ]);
    await tester.pump();
    expect(find.text('놓으면 첨부'), findsNothing);
    expect(folders, [sub.path]);
    expect(got.single.name, 'notes.txt');
    expect(utf8.decode((await tester.runAsync(() => got.single.open().expand((b) => b).toList()))!), 'hello');

    // A dialog on top takes the drop away from the page below.
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    await platform('entered', [100.0, 100.0]);
    await platform('updated', [110.0, 100.0]);
    await platform('performOperation', [file.path]);
    await tester.pump();
    expect(got, hasLength(1));
    await tester.runAsync(() => dir.delete(recursive: true));
  });

  testWidgets('the composer allows typing during uploads and sends only after they finish', (
    tester,
  ) async {
    // The narrow layout on a desktop host draws the window's title bar.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('up')))!;
    final file = File('${dir.path}/shot.png');
    await tester.runAsync(() => file.writeAsBytes([1, 2, 3]));
    var upload = Completer<Map<String, dynamic>>();
    final inputs = <Map>[];
    final conn = _FnConn(key, (method, params) {
      switch (method) {
        case 'upload.put':
          return upload.future;
        case 'session.input':
          inputs.add(params as Map);
          return {};
      }
      return method.endsWith('.list') || method == 'session.events' ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Widget view(Key k) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SessionView(key: k, conn: conn, sessionId: 's'),
      ),
    );
    await tester.pumpWidget(view(const ValueKey(1)));
    await tester.pump();
    Future<void> drop() async {
      Future<void> platform(String method, Object args) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
      await platform('entered', [300.0, 300.0]);
      await platform('updated', [310.0, 300.0]);
      await platform('performOperation', [file.path]);
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
    }

    await drop();
    TextField field() => tester.widget<TextField>(find.byType(TextField).last);
    expect(find.text('shot.png'), findsOneWidget, reason: 'going up');
    expect(field().readOnly, isFalse);
    expect(find.text('파일을 올리는 중… 다 올라가면 보낼 수 있습니다'), findsOneWidget);
    final sendWhileUploading = find.descendant(
      of: find.byTooltip('파일을 올리는 중입니다'),
      matching: find.byType(FilledButton),
    );
    expect(tester.widget<FilledButton>(sendWhileUploading).onPressed, isNull);

    // Another tab and back: the view is built anew, the upload is still there.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(view(const ValueKey(2)));
    await tester.pump();
    expect(find.byTooltip('올리기 취소'), findsOneWidget);

    // Cancelled: the piece in flight is dropped.
    await tester.tap(find.byTooltip('올리기 취소'));
    await tester.pump();
    expect(find.byTooltip('올리기 취소'), findsNothing);
    expect(field().readOnly, isFalse);
    upload.complete({'id': 'x', 'path': '/u/x'});
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(find.text('shot.png'), findsNothing, reason: 'not attached after a cancel');

    // Up in full: attached, and it goes with the next message.
    upload = Completer<Map<String, dynamic>>();
    await drop();
    await tester.enterText(find.byType(TextField).last, 'look at this');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 300));
    expect(inputs, isEmpty);
    expect(field().controller!.text, 'look at this');

    upload.complete({'id': 'ab12-shot.png', 'path': '/u/ab12-shot.png'});
    for (var i = 0; i < 20 && sendWhileUploading.evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(sendWhileUploading, findsNothing);
    expect(inputs, isEmpty);
    expect(field().controller!.text, 'look at this');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    for (var i = 0; i < 20 && inputs.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(inputs.single['text'], 'look at this');
    expect(inputs.single['attachments'], ['ab12-shot.png']);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => dir.delete(recursive: true));
  });

  testWidgets('a message that fails to send comes back to the input', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final sending = Completer<Map<String, dynamic>>();
    final conn = _FnConn(key, (method, params) {
      if (method == 'session.input') return sending.future;
      return method.endsWith('.list') || method == 'session.events' ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'fail'),
        ),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField).last;
    String text() => tester.widget<TextField>(field).controller!.text;
    await tester.enterText(field, 'first');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 100));
    expect(text(), '');

    await tester.enterText(field, 'second');
    sending.completeError(Exception('offline'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(text(), 'first\nsecond');
    await tester.pumpWidget(const SizedBox());
  });

  test('a tab dragged along its bar or onto another lands where it was dropped', () {
    final l = PaneLayout()
      ..open('a')
      ..open('b')
      ..open('c')
      ..open('d');
    List<String> tabs() => l.focused.tabs;
    l.move('a', l.focused, index: 3); // before d
    expect(tabs(), ['b', 'c', 'a', 'd']);
    expect(l.focused.selected, 'a');
    l.move('d', l.focused, index: 0);
    expect(tabs(), ['d', 'b', 'c', 'a']);
    l.move('b', l.focused, index: 4); // past the end
    expect(tabs(), ['d', 'c', 'a', 'b']);
    l.move('c', l.focused, index: 2); // just after itself: stays
    expect(tabs(), ['d', 'c', 'a', 'b']);
    l.move('c', l.focused); // onto its own bar, nowhere in particular
    expect(tabs(), ['d', 'c', 'a', 'b']);

    // Into another pane, between its tabs.
    final first = l.focused;
    final other = l.split(first, SplitSide.right, move: 'b')!;
    l.move('a', other, index: 0);
    expect(other.tabs, ['a', 'b']);
    expect(first.tabs, ['d', 'c']);
    expect(l.focused, other);
    l.move('d', other, index: 1);
    expect(other.tabs, ['a', 'd', 'b']);
  });

  test('Ctrl+Tab goes through the tabs of every pane', () {
    final l = PaneLayout()
      ..open('a')
      ..open('b');
    l.split(l.focused, SplitSide.right, move: 'b');
    l.open('c');
    final order = <String?>[];
    final start = l.focused.selected;
    for (var i = 0; i < 3; i++) {
      l.cycle(1);
      order.add(l.focused.selected);
    }
    expect(order.toSet(), {'a', 'b', 'c'});
    expect(l.focused.selected, start, reason: 'wraps around');
    l.cycle(1);
    l.cycle(-1);
    expect(l.focused.selected, start);

    // One tab in each pane is still something to switch between.
    final two = PaneLayout()
      ..open('x')
      ..open('y');
    two.split(two.focused, SplitSide.right, move: 'y');
    final was = two.focused;
    two.cycle(1);
    expect(two.focused, isNot(was));

    final one = PaneLayout()..open('x');
    one.cycle(1);
    expect(one.focused.selected, 'x');
  });

  testWidgets('repositories list by owner, a page at a time, and search on the server', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final asked = <Map>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'github.status') return {'loggedIn': true, 'login': 'me'};
      if (method == 'github.owners') {
        return [
          {'login': 'me', 'kind': 'user'},
          {'login': 'acme', 'kind': 'org'},
          {'kind': 'shared'},
        ];
      }
      if (method == 'github.repos') {
        final p = params as Map;
        asked.add(p);
        final owner = p['owner'] as String? ?? 'friend';
        final page = p['page'] as int;
        final q = p['query'] as String? ?? '';
        return {
          'repos': [
            for (var i = 0; i < 30; i++)
              {
                'fullName': '$owner/r$q$page-$i',
                'name': 'r$q$page-$i',
                'owner': owner,
                'updatedAt': '2026-11-03T01:52:21Z',
              },
          ],
          'more': page < 2,
        };
      }
      return method.endsWith('.list') ? const [] : {};
    });
    final nav = GlobalKey<NavigatorState>();
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()));
    unawaited(showAddProjectDialog(nav.currentContext!, conn));
    await tester.pumpAndSettle();

    // The account opens first, one page of it.
    expect(asked.single['owner'], 'me');
    expect(asked.single['kind'], 'user');
    expect(find.textContaining('r1-0', findRichText: true), findsOneWidget);

    // The search box's cursor blinks, so nothing ever settles for good.
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    // Scrolling to the end brings the next page, and the last stops there.
    final list = find.descendant(of: find.byType(ListView).first, matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.textContaining('r2-29', findRichText: true), 400, scrollable: list);
    await settle();
    expect(asked.map((p) => p['page']), [1, 2]);

    // Choosing an organization lists it from the start.
    await tester.tap(find.byType(DropdownButton<GitHubOwner>));
    await settle();
    expect(find.text('공유받은 저장소').last, findsOneWidget);
    await tester.tap(find.text('acme').last);
    await settle();
    expect(asked.last, {'kind': 'org', 'owner': 'acme', 'page': 1});

    // Typing searches once it settles, not per letter.
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(find.byType(TextField).first, 'api');
    await tester.pump(const Duration(seconds: 1));
    await settle();
    expect(asked.last, {'kind': 'org', 'owner': 'acme', 'query': 'api', 'page': 1});
    expect(asked.where((p) => p['query'] == 'a'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  test('a conversation with rewound turns left out keeps going', () async {
    // sailboat's view after a rewind: seqs 4..6 were rewound away.
    var calls = 0;
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      calls++;
      final since = (params as Map)['sinceSeq'] as int;
      final all = [
        for (final n in [1, 2, 3, 7, 8]) {'seq': n, 'kind': 'user', 'text': 'm$n'},
      ];
      return {
        'session': {'id': 's', 'state': 'idle', 'transcriptId': 't#3'},
        'events': all.where((e) => (e['seq'] as int) > since).toList(),
      };
    });
    final ctl = SessionController(conn, 's', null);
    await ctl.resync();
    expect(ctl.events.map((e) => e.seq), [1, 2, 3, 7, 8], reason: 'the gap is not events missed');

    // Live events go on from there.
    ctl.addEvents([ev(9, EventKind.assistantText, text: 'next')]);
    expect(ctl.events.map((e) => e.seq), [1, 2, 3, 7, 8, 9]);
    expect(calls, 1, reason: 'no refetching');
  });

  test('sentences name the session\'s agent, with the particle its name takes', () {
    expect(agentName(null, null), 'Claude Code');
    expect(agentName(null, 'claude', short: true), 'Claude');
    expect(josa('Claude Code', '을', '를'), 'Claude Code를');
    expect(josa('Claude', '이', '가'), 'Claude가');
    expect(josa('Codex', '을', '를'), 'Codex를');
    expect(josa('Antigravity', '이', '가'), 'Antigravity가');
    expect(josa('GitHub Copilot', '을', '를'), 'GitHub Copilot을');
    expect(josa('Grok', '이', '가'), 'Grok이');
    expect(josa('클로드', '을', '를'), '클로드를');
    expect(josa('코덱스랑', '을', '를'), '코덱스랑을');
  });

  testWidgets('session header puts crowded badges below the title and keeps the model visible', (tester) async {
    await tester.binding.setSurfaceSize(const Size(950, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: SessionView(conn: conn, sessionId: 'header', embedded: true)),
      ),
    );
    conn.controller('header').updateInfo(SessionInfo.fromJson({
      'id': 'header',
      'title': 'ARC Build Pipeline',
      'cwd': '/projects/arc-android',
      'agent': 'codex',
      'chat': true,
      'model': 'GPT-6.2 Ultra',
      'state': 'working',
      'permissionMode': 'bypassPermissions',
      'agents': [
        {'id': 'a1', 'type': 'Explore', 'running': true},
        {'id': 'a2', 'type': 'Explore', 'running': true},
      ],
      'workflows': [
        {'id': 'w1', 'running': true},
      ],
      'tasks': [
        {'id': 't1', 'kind': 'shell', 'running': true},
      ],
    }));

    final title = find.text('ARC Build Pipeline');
    final model = find.text('GPT-6.2 Ultra').first;
    final agents = find.byTooltip('실행 중인 에이전트 보기');
    final tasks = find.byTooltip('실행 중인 백그라운드 작업 보기');
    for (final width in [950.0, 375.0]) {
      await tester.binding.setSurfaceSize(Size(width, 800));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.renderObject<RenderParagraph>(title).didExceedMaxLines, isFalse);
      expect(tester.getTopLeft(agents).dy, greaterThan(tester.getBottomLeft(title).dy));
      expect(tasks.hitTestable(), findsOneWidget);
      expect(model.hitTestable(), findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(model).didExceedMaxLines, isFalse);
    }
  });

  testWidgets("on a phone the input's buttons fit: the mode reads whole, ultracode inside the effort", (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    // An iPhone's width (a test before may have left a surface size set).
    await tester.binding.setSurfaceSize(const Size(375, 812));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'ph', embedded: true),
        ),
      ),
    );
    conn
        .controller('ph')
        .updateInfo(
          SessionInfo.fromJson({
            'id': 'ph',
            'state': 'working',
            'permissionMode': 'bypassPermissions',
            'ultracode': true,
          }),
        );
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'no overflow');
    final send = find.ancestor(of: find.byIcon(Icons.send_rounded), matching: find.byType(FilledButton));
    expect(tester.getSize(send), const Size.square(34));
    expect(tester.getSize(find.byTooltip('파일 첨부')), const Size.square(34));
    final mode = tester.renderObject<RenderParagraph>(find.text(PermissionMode.shortLabel('bypassPermissions')));
    expect(mode.didExceedMaxLines, isFalse, reason: 'the mode reads whole, not cut');
    expect(find.byTooltip('ultracode 켜짐'), findsOneWidget, reason: 'shown inside the effort button');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('scrolled up, a button takes the chat back to its latest message', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'sc', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('sc');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'sc', 'state': 'idle'}));
    ctl.addEvents([
      for (var i = 1; i <= 60; i++) TimelineEvent(seq: i, kind: EventKind.assistantText, text: 'Reply number $i.'),
    ]);
    await tester.pump();
    final button = find.byTooltip('맨 아래로');
    double opacity() =>
        tester.widget<AnimatedOpacity>(find.ancestor(of: button, matching: find.byType(AnimatedOpacity))).opacity;
    expect(opacity(), 0, reason: 'at the latest: hidden');
    await tester.drag(find.text('Reply number 60.'), const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(opacity(), 1);
    expect(find.text('Reply number 60.'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('Reply number 60.'), findsOneWidget);
    expect(opacity(), 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the disabled rewind tooltip refers to the session', (tester) async {
    final prompt = TimelineEvent(seq: 1, kind: EventKind.user, text: 'hello', uuid: 'u1');
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.dark).copyWith(platform: TargetPlatform.android),
      home: Scaffold(
        body: ChatActions(onRewind: null, child: TimelineTile(UserItem(prompt))),
      ),
    ));
    expect(find.byTooltip('세션이 실행 중이고 작업이 끝난 상태에서 되돌릴 수 있습니다'), findsOneWidget);
  });

  for (final agent in ['claude', 'codex']) {
    testWidgets('Fast mode for $agent shows the confirmed state in the composer', (tester) async {
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final changes = <bool>[];
      Map<String, dynamic> info(bool fast) => {
        'id': 'speed-$agent',
        'agent': agent,
        'state': 'idle',
        'chat': true,
        'fastAvailable': true,
        'fastMode': fast,
      };
      final conn = _FnConn(key, (method, params) {
        if (method == 'session.setFast') {
          final enabled = (params as Map)['enabled'] as bool;
          changes.add(enabled);
          return info(enabled);
        }
        return method.endsWith('.list') ? const [] : {};
      });
      final ctl = conn.controller('speed-$agent');
      ctl.updateInfo(SessionInfo.fromJson(info(false)));
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: SessionView(conn: conn, sessionId: 'speed-$agent', embedded: true)),
      ));
      for (final enabled in [true, false]) {
        await tester.tap(find.byTooltip('Effort: 모델이 얼마나 깊이 생각할지'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Fast'));
        await tester.pumpAndSettle();
        expect(changes.last, enabled);
        expect(find.byTooltip('Fast 켜짐'), enabled ? findsOneWidget : findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('switch Claude and Codex models from the header and more menu', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final changes = <Object?>[];
    final claudeModels = Completer<List<Map<String, String>>>();
    final conn = _FnConn(key, (method, params) {
      if (method == 'session.claudeModels') return claudeModels.future;
      if (method == 'session.setModel') changes.add(params);
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: SessionView(conn: conn, sessionId: 'pick', embedded: true)),
      ),
    );
    final ctl = conn.controller('pick');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'pick', 'state': 'idle'}));
    await tester.pump();
    await tester.tap(find.byTooltip('모델 변경'));
    await tester.pump();
    expect(find.text('모델 목록 불러오는 중…'), findsOneWidget);
    claudeModels.complete([{'id': 'fable', 'name': 'Fable 5.2'}]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fable 5.2'));
    await tester.pumpAndSettle();
    expect(changes.single, {'id': 'pick', 'model': 'fable'});

    ctl.updateInfo(SessionInfo.fromJson({
      'id': 'pick',
      'state': 'idle',
      'agent': 'codex',
      'models': [
        {'id': 'test-model', 'name': 'Test Model'},
      ],
    }));
    await tester.pump();
    await tester.tap(find.byTooltip('더보기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('모델 변경'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test Model'));
    await tester.pumpAndSettle();
    expect(changes.last, {'id': 'pick', 'model': 'test-model'});
  });

  testWidgets('ultracode shows in the effort button, and turns in its menu', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <(String, Object?)>[];
    final conn = _FnConn(key, (method, params) {
      calls.add((method, params));
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'uc', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('uc');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'uc', 'state': 'idle', 'ultracode': true}));
    // The turn on itself, as an event: nothing to draw in the chat.
    ctl.addEvents([TimelineEvent(seq: 1, kind: 'ultracode', text: 'on')]);
    await tester.pump();
    expect(find.text('on'), findsNothing);
    // No chip of its own: a mark in the effort button.
    expect(find.text('ultracode'), findsNothing);
    expect(find.byTooltip('ultracode 켜짐'), findsOneWidget);
    // Its menu: the levels, and one ultracode row with its switch.
    await tester.tap(find.byTooltip('Effort: 모델이 얼마나 깊이 생각할지'));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    await tester.tap(find.text('ultracode'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.$1 == 'session.setEffort').single.$2, {'id': 'uc', 'effort': 'ultracode off'});

    ctl.updateInfo(SessionInfo.fromJson({'id': 'uc', 'state': 'idle'}));
    await tester.pump();
    expect(find.byTooltip('ultracode 켜짐'), findsNothing);
    await tester.tap(find.byTooltip('Effort: 모델이 얼마나 깊이 생각할지'));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    await tester.tap(find.text('ultracode'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.$1 == 'session.setEffort').last.$2, {'id': 'uc', 'effort': 'ultracode on'});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a Codex session says Codex is starting, not Claude Code', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    conn.agents = [
      CodingAgent(id: 'claude', name: 'Claude Code', installed: true),
      CodingAgent(id: 'codex', name: 'Codex', installed: true),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'cx', embedded: true),
        ),
      ),
    );
    conn
        .controller('cx')
        .updateInfo(SessionInfo.fromJson({'id': 'cx', 'state': 'starting', 'agent': 'codex', 'chat': true}));
    await tester.pump();
    expect(find.text('Codex를 시작하는 중…'), findsOneWidget);
    expect(find.textContaining('Claude'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('on a phone, swiping the input box down puts the keyboard away, and a long input scrolls', (
    tester,
  ) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'kb', embedded: true),
        ),
      ),
    );
    conn.controller('kb').updateInfo(SessionInfo.fromJson({'id': 'kb', 'state': 'idle'}));
    await tester.pump();
    final field = find.byType(TextField).last;
    expect(tester.widget<TextField>(field).maxLines, 8);

    await tester.tap(field);
    await tester.pump();
    final editing = tester.state(find.byType(EditableText).last);
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    // The keyboard coming up keeps the field as it was, so it keeps the
    // focus (built anew, it lost it and the keyboard went away).
    expect(tester.state(find.byType(EditableText).last), same(editing));
    expect(tester.testTextInput.isVisible, isTrue);
    expect(tester.widget<TextField>(field).maxLines, 5, reason: 'fewer lines above the keyboard');
    // Nothing shows for it; a swipe down on the box's edge, beside the text.
    expect(find.bySemanticsLabel('키보드 내리기'), findsNothing);
    final box = tester.getRect(find.ancestor(of: field, matching: find.byType(Container)).first);
    await tester.dragFrom(Offset(box.center.dx, box.top + 3), const Offset(0, 40));
    await tester.pump();
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('pages Claude published show in the inspector', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ctl = conn.controller('arts');
    ctl.updateInfo(
      SessionInfo.fromJson({
        'id': 'arts',
        'state': 'idle',
        'artifacts': [
          {'url': 'https://claude.ai/artifact/abc', 'title': 'UI 설계 근거', 'version': 9},
        ],
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: Inspector(ctl: ctl)),
      ),
    );
    await tester.pump();
    expect(find.text('아티팩트 · 1'), findsOneWidget);
    expect(find.text('UI 설계 근거'), findsOneWidget);
    expect(find.text('버전 9'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('ports Claude shared show in the inspector, whose sections fold', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final ctl = conn.controller('ports');
    ctl.updateInfo(
      SessionInfo.fromJson({
        'id': 'ports',
        'state': 'idle',
        'ports': [
          {'port': 5173, 'label': 'Vite dev server', 'path': '/'},
        ],
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: Inspector(ctl: ctl)),
      ),
    );
    await tester.pump();
    expect(find.text(':5173'), findsOneWidget);
    expect(find.text('Vite dev server · Claude가 공유'), findsOneWidget);
    // Folded to its title, and back.
    await tester.tap(find.text('포트 · 1'));
    await tester.pump();
    expect(find.text(':5173'), findsNothing);
    await tester.tap(find.text('포트 · 1'));
    await tester.pump();
    expect(find.text(':5173'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets("a session's shell opens under it in its folder, and closes when it ends", (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final opened = <Object?>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'shell.open') {
        opened.add(params);
        return {'id': 'sh${opened.length}', 'cwd': '/srv/app', 'shell': 'bash', 'startedAt': '2026-11-29T00:00:00Z'};
      }
      return method.endsWith('.list') ? const [] : {};
    });
    var closed = 0;
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(
            conn: conn,
            sessionId: 'shs',
            embedded: true,
            shellOpen: true,
            onCloseShell: () => closed++,
          ),
        ),
      ),
    );
    conn.controller('shs').updateInfo(SessionInfo.fromJson({'id': 'shs', 'state': 'idle', 'cwd': '/srv/app'}));
    await tester.pump();
    await tester.pump();
    expect(opened, [
      {'cwd': '/srv/app'},
    ]);
    expect(find.text('셸 · bash'), findsOneWidget);
    // Claude Code's screen is not one of them: the view's toggle shows it.
    expect(find.text('Claude Code'), findsNothing);
    expect(find.text('bash 1'), findsNothing, reason: 'one shell shows alone');
    // A second one, listed beside the first.
    await tester.tap(find.byTooltip('새 터미널'));
    await tester.pump();
    await tester.pump();
    expect(opened, hasLength(2));
    expect(find.text('bash 1'), findsOneWidget);
    expect(find.text('bash 2'), findsOneWidget);
    await tester.tap(find.text('bash 1'));
    await tester.pump();
    expect(find.byKey(const ValueKey('sh1')), findsOneWidget);
    await conn.closeShell(conn.shells.last);
    await tester.pump();
    expect(closed, 0, reason: 'one left');
    // The last one exits: the panel goes (Claude's screen is the view's toggle).
    await conn.closeShell(conn.shells.single);
    await tester.pump();
    expect(closed, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a new session picks its agent; another agent shows as its terminal', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <(String, Object?)>[];
    final conn = _FnConn(key, (method, params) {
      calls.add((method, params));
      if (method == 'session.setAgent') return {'id': 'ag', 'state': 'new', 'agent': 'codex'};
      return method.endsWith('.list') ? const [] : {};
    });
    conn.agents = [
      CodingAgent(id: 'claude', name: 'Claude Code', installed: true),
      CodingAgent(id: 'codex', name: 'Codex', installed: true),
      CodingAgent(id: 'goose', name: 'Goose'),
    ];
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'ag', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('ag');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'ag', 'state': 'new'}));
    await tester.pump();
    expect(find.text('Claude Code'), findsOneWidget);
    expect(find.text('Goose'), findsNothing, reason: 'not installed');
    await tester.tap(find.text('Codex'));
    await tester.pump();
    expect(calls.where((c) => c.$1 == 'session.setAgent').single.$2, {'id': 'ag', 'agent': 'codex'});
    // Started: Codex has no chat, only its terminal.
    ctl.updateInfo(SessionInfo.fromJson({'id': 'ag', 'state': 'idle', 'agent': 'codex'}));
    await tester.pump();
    expect(find.byType(TerminalPanel), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget, reason: 'its name in the header');
    // A server that reads Codex's transcript shows its chat.
    ctl.updateInfo(SessionInfo.fromJson({'id': 'ag', 'state': 'idle', 'agent': 'codex', 'chat': true}));
    await tester.pump();
    expect(find.byType(TerminalPanel), findsNothing);
    expect(find.byTooltip('터미널로 보기'), findsWidgets, reason: 'and the switch to its terminal');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a session stopped for idling keeps its input, and a message goes out', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final sent = <Object?>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'session.input') sent.add(params);
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'idl', embedded: true),
        ),
      ),
    );
    conn.controller('idl').updateInfo(SessionInfo.fromJson({'id': 'idl', 'state': 'exited', 'idleStopped': true}));
    await tester.pump();
    expect(find.text('재개'), findsNothing, reason: 'no stopped bar');
    expect(find.textContaining('쉬고 있어 Claude를 껐습니다'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'pick it up');
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pump();
    expect(sent.single, containsPair('text', 'pick it up'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets("the input's bottom row: every button as tall as the others", (tester) async {
    debugIsDesktop = true;
    addTearDown(() => debugIsDesktop = null);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'row', embedded: true),
        ),
      ),
    );
    conn.controller('row').updateInfo(SessionInfo.fromJson({'id': 'row', 'state': 'working'}));
    await tester.pump();
    final send = tester.getSize(
      find.ancestor(of: find.byIcon(Icons.send_rounded), matching: find.byType(FilledButton)),
    );
    final stop = tester.getSize(find.ancestor(of: find.text('중단'), matching: find.byType(OutlinedButton)));
    final slash = tester.getSize(find.ancestor(of: find.text('/명령'), matching: find.byType(OutlinedButton)));
    expect(send, const Size.square(26));
    expect(tester.getSize(find.byTooltip('파일 첨부')), send);
    expect(stop.height, send.height);
    expect(slash.height, send.height);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('the terminal: a right click offers copy, paste and clear; clear empties it', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    final ctl = conn.controller('term');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'term', 'state': 'idle'}));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SizedBox(width: 600, height: 300, child: TerminalPanel(ctl: ctl)),
        ),
      ),
    );
    await tester.pump();
    ctl.terminal.write('hello world\r\nsecond line\r\n');
    await tester.pump();
    await tester.tapAt(const Offset(100, 50), buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('붙여넣기'), findsOneWidget);
    expect(find.textContaining('화면 지우기'), findsOneWidget);
    await tester.tap(find.textContaining('화면 지우기'));
    await tester.pumpAndSettle();
    expect(ctl.terminal.buffer.getText().trim(), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets("a program's OSC 52 copy reaches the clipboard, not an old one replayed", (tester) async {
    final copied = <String?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String?);
      return null;
    });
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    final ctl = conn.controller('osc');
    Uint8List osc(String text) => Uint8List.fromList(utf8.encode('\x1b]52;c;${base64Encode(utf8.encode(text))}\x07'));
    // On attaching, the screen so far comes again: its copy is old.
    ctl.onTerminalData(TerminalData(sessionId: 'osc', data: osc('old copy'), reset: true));
    await tester.pump();
    expect(copied, isEmpty);
    // Live: Claude Code's /copy.
    ctl.onTerminalData(TerminalData(sessionId: 'osc', data: osc('복사할 답'), reset: false));
    await tester.pump();
    expect(copied, ['복사할 답']);
  });

  testWidgets('a shell command and its output show in one block', (tester) async {
    final use = TimelineEvent(
      seq: 1,
      kind: EventKind.toolUse,
      toolName: 'Bash',
      toolUseId: 't',
      input: {'command': 'ls server'},
    );
    final res = TimelineEvent(seq: 2, kind: EventKind.toolResult, toolUseId: 't', text: 'go.mod');
    final run = RunItem(TimelineEvent(seq: 3, kind: EventKind.shell, text: 'git status'), shell: true)
      ..output = TimelineEvent(seq: 4, kind: EventKind.shellOutput, text: '?? notes.txt');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Column(
            children: [
              ToolRow(use: use, result: res),
              TimelineTile(run),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.descendant(of: find.byType(ToolRow), matching: find.byType(InkWell)).first);
    await tester.tap(find.textContaining('git status', findRichText: true).first);
    await tester.pump();
    final blocks = tester.widgetList<ShellView>(find.byType(ShellView)).toList();
    expect(blocks.map((b) => (b.command, b.output)), [('ls server', 'go.mod'), ('git status', '?? notes.txt')]);
    for (final b in find.byType(ShellView).evaluate()) {
      // Command and output in the same text.
      final text = (b.findRenderObject() != null)
          ? find.descendant(of: find.byWidget(b.widget), matching: find.byType(RichText))
          : null;
      final plain = tester.widget<RichText>(text!.first).text.toPlainText();
      expect(plain, contains(r'$ '));
      expect(plain.split('\n'), hasLength(2));
    }
  });

  testWidgets('Tab takes the prompt Claude Code suggests into an empty input', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'sg', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('sg');
    ctl.addEvents([ev(1, EventKind.user, text: 'outline it'), ev(2, EventKind.assistantText, text: 'done')]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 'sg', 'state': 'idle', 'suggestion': 'now write the tests'}));
    await tester.pump();
    final field = find.byType(TextField).last;
    expect(find.textContaining('now write the tests'), findsWidgets);
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, 'now write the tests');

    // Not over something typed, and not while Claude works.
    tester.widget<TextField>(field).controller!.text = 'mine';
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, 'mine');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('updates that leave the conversation as it was rebuild none of its rows', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'rb', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('rb');
    ctl.addEvents([ev(1, EventKind.user, text: 'hi'), ev(2, EventKind.assistantText, text: '**hello**')]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 'rb', 'state': 'working'}));
    await tester.pump();
    List<Widget> rows() => tester.widgetList(find.byType(TimelineTile)).toList();
    final before = rows();
    expect(before, hasLength(2));

    // A status update, then a reply streaming in: the rows stay the same widgets.
    ctl.updateInfo(SessionInfo.fromJson({'id': 'rb', 'state': 'working', 'title': 'Renamed'}));
    await tester.pump();
    ctl.updateInfo(SessionInfo.fromJson({'id': 'rb', 'state': 'working', 'streaming': 'Wri'}));
    await tester.pump();
    final during = rows();
    expect(during, hasLength(3));
    expect(before.every((w) => during.any((d) => identical(d, w))), isTrue);

    // A new event builds the list again, but the rows whose events did not
    // change are kept: only the new reply's row is made.
    ctl.addEvents([ev(3, EventKind.assistantText, text: 'Written')]);
    await tester.pump();
    expect(before.every((w) => rows().any((d) => identical(d, w))), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  test('a theme is the same object until its palette changes', () {
    final t = builtInThemes[2];
    expect(identical(t.palette, t.palette), isTrue);
    expect(identical(themeFor(Brightness.dark, t.palette), themeFor(Brightness.dark, t.palette)), isTrue);
  });

  testWidgets('a queued message is sent now from the chat while Claude works', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <String>[];
    final conn = _FnConn(key, (method, params) {
      calls.add(method);
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'sn', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('sn');
    ctl.addEvents([ev(1, EventKind.user, text: 'long job'), ev(2, EventKind.queued, text: 'do this first')]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 'sn', 'state': 'working'}));
    await tester.pump();
    expect(find.text('do this first'), findsOneWidget);
    await tester.tap(find.text('지금 보내기'));
    await tester.pump();
    expect(calls, contains('session.sendNow'));
    await tester.tap(find.text('취소'));
    await tester.pump();
    expect(calls, contains('session.dropQueued'));

    // Nothing to cut short or take back once Claude is idle.
    ctl.updateInfo(SessionInfo.fromJson({'id': 'sn', 'state': 'idle'}));
    await tester.pump();
    expect(find.text('지금 보내기'), findsNothing);
    expect(find.text('취소'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a prompt rewinds the session to before it, and comes back to the input', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <Map>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'session.rewind') {
        calls.add(params as Map);
        return {'text': 'second try'};
      }
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 'rw', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('rw');
    ctl.addEvents([
      TimelineEvent.fromJson({'seq': 1, 'kind': 'user', 'text': 'first', 'uuid': 'u1'}),
      ev(2, EventKind.assistantText, text: 'one'),
      TimelineEvent.fromJson({'seq': 3, 'kind': 'user', 'text': 'second try', 'uuid': 'u3'}),
      ev(4, EventKind.assistantText, text: 'two'),
    ]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 'rw', 'state': 'working'}));
    await tester.pump();

    // Hovering a prompt offers it; not while Claude works.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.text('second try')));
    await mouse.moveTo(tester.getCenter(find.text('second try')));
    await tester.pump();
    final button = find.byKey(const ValueKey('rewind-u3'));
    expect(button, findsOneWidget);
    expect(tester.widget<IconButton>(button).onPressed, isNull);

    ctl.updateInfo(SessionInfo.fromJson({'id': 'rw', 'state': 'idle'}));
    await tester.pump();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('이 메시지 전으로 되돌릴까요?'), findsOneWidget);
    await tester.tap(find.text('대화만'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(calls.single, {'id': 'rw', 'uuid': 'u3', 'restore': 'Restore conversation'});
    final input = tester.widget<TextField>(find.byType(TextField).last).controller!;
    expect(input.text, 'second try');
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'touch selection follows the visible chat text after scrolling and zooming',
    (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      const target = 'alpha beta gamma delta';
      final controller = ScrollController(initialScrollOffset: 600);
      addTearDown(controller.dispose);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Zoom(
            zoom: 0.75,
            child: Scaffold(
              body: TimelineList(
                controller: controller,
                items: [
                  for (var i = 0; i < 40; i++)
                    UserItem(ev(i, EventKind.user, text: '$target $i')),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final rows = find
          .textContaining(target, findRichText: true)
          .hitTestable();
      final row = rows.at(rows.evaluate().length ~/ 2);
      final paragraph = tester.renderObject<RenderParagraph>(row);
      Offset at(int index) {
        final rect = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: index, extentOffset: index + 1),
            )
            .single;
        return paragraph.localToGlobal(rect.toRect().center);
      }

      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      final gesture = await tester.startGesture(
        at(7),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout);
      expect(
        region.contextMenuButtonItems.map((button) => button.type),
        contains(ContextMenuButtonType.copy),
      );
      await gesture.moveTo(at(13));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      region.contextMenuButtonItems
          .firstWhere((button) => button.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pump();
      expect(copied, 'beta gamma');
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a selection runs across lines and messages, and copies as one', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 's', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('s');
    ctl.addEvents([
      ev(1, EventKind.user, text: 'first question'),
      ev(2, EventKind.assistantText, text: 'Alpha paragraph.\n\nBeta paragraph.'),
      ev(3, EventKind.assistantText, text: 'Gamma reply.'),
    ]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await tester.pump();

    final from = tester.getTopLeft(find.textContaining('Alpha', findRichText: true)) + const Offset(1, 6);
    final to = tester.getBottomRight(find.textContaining('Gamma', findRichText: true)) - const Offset(1, 4);
    final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await g.moveTo(to);
    await tester.pump();
    await g.up();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, isNotNull);
    expect(copied, contains('Alpha paragraph.'));
    expect(copied, contains('Beta paragraph.'));
    expect(copied, contains('Gamma reply'));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a reply shows as Claude writes it, then as the transcript has it', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => method.endsWith('.list') ? const [] : {});
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 's', embedded: true),
        ),
      ),
    );
    final ctl = conn.controller('s');
    ctl.addEvents([ev(1, EventKind.user, text: 'write a list')]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'working', 'streaming': '1. Bowline\n2. Cleat'}));
    await tester.pump();
    expect(find.textContaining('Cleat', findRichText: true), findsOneWidget);
    expect(find.text('작성 중'), findsOneWidget);
    expect(find.text('… 앞부분은 답변이 끝나면 보입니다'), findsNothing);

    // Only the end on the terminal: said so.
    ctl.updateInfo(
      SessionInfo.fromJson({'id': 's', 'state': 'working', 'streaming': '9. Hitch', 'streamingCut': true}),
    );
    await tester.pump();
    expect(find.text('… 앞부분은 답변이 끝나면 보입니다'), findsOneWidget);

    // The transcript's reply takes its place.
    ctl.addEvents([ev(2, EventKind.assistantText, text: '1. Bowline\n2. Cleat\n9. Hitch')]);
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await tester.pump();
    expect(find.text('작성 중'), findsNothing);
    expect(find.textContaining('Hitch', findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a session can be used as the bare terminal, started from there', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    var state = 'new';
    final calls = <String>[];
    final conn = _FnConn(key, (method, params) {
      calls.add(method);
      switch (method) {
        case 'session.subscribe':
          return {
            'session': {'id': 's', 'state': state},
            'events': const [],
          };
        case 'session.resume':
          state = 'idle';
          return {'id': 's', 'state': state};
      }
      return method.endsWith('.list') || method == 'session.events' ? const [] : {};
    });
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 's', embedded: true),
        ),
      ),
    );
    await tester.pump();
    conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'new'}));
    await tester.pump();
    expect(find.byType(TerminalPanel), findsNothing);
    expect(find.byType(TextField), findsWidgets);

    await tester.tap(find.byTooltip('터미널로 보기'));
    await tester.pump();
    expect(find.byType(TextField), findsNothing, reason: 'no composer in the terminal view');
    expect(find.text('터미널에서 Claude Code를 시작합니다'), findsOneWidget);

    await tester.tap(find.text('시작'));
    await tester.pump();
    await tester.pump();
    expect(calls, contains('session.resume'));
    expect(find.byType(TerminalPanel), findsOneWidget);
    expect(calls, contains('terminal.attach'));

    await tester.tap(find.byTooltip('채팅으로 보기'));
    await tester.pump();
    expect(find.byType(TerminalPanel), findsNothing);
    expect(calls, contains('terminal.detach'));
    await tester.pumpWidget(const SizedBox());
  });

  test('the terminal keeps the server sized to it through attaches, restarts and other devices', () async {
    final calls = <String>[];
    final attach = Completer<void>();
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      final p = params as Map;
      calls.add(switch (method) {
        'terminal.attach' || 'terminal.resize' => '$method ${p['cols']}x${p['rows']}',
        _ => method,
      });
      return method == 'terminal.attach' && !attach.isCompleted ? attach.future.then((_) => {}) : {};
    });
    final ctl = SessionController(conn, 's', null);
    final t = ctl.terminal..resize(100, 30);
    final attached = ctl.attachTerminal();
    // The view is laid out again before the server answers.
    t.resize(120, 50);
    attach.complete();
    await attached;
    await pumpEventQueue();
    expect(calls, ['terminal.attach 100x30', 'terminal.resize 120x50']);

    // Claude stops and starts again in a new process: attach to it.
    calls.clear();
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'exited'}));
    t.resize(120, 40); // not attached: nothing to tell
    ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await pumpEventQueue();
    expect(calls, ['terminal.attach 120x40']);

    // Typing claims the size back from another device, now and then.
    calls.clear();
    t.textInput('a');
    t.textInput('b');
    await pumpEventQueue();
    expect(calls, ['terminal.resize 120x40', 'terminal.input', 'terminal.input']);

    // A new connection attaches again; closing the view detaches.
    calls.clear();
    ctl.reattachTerminal();
    await pumpEventQueue();
    await ctl.detachTerminal();
    expect(calls, ['terminal.attach 120x40', 'terminal.detach']);
  });

  test('terminal typing sends the size claim with the first key on a capable server', () async {
    final calls = <(String, Map)>[];
    final conn = _FnConn(await DhKeyPair.generate(), (method, params) {
      calls.add((method, params as Map));
      return {};
    })..info = ServerInfo.fromJson({'terminalInputSize': true});
    final ctl = SessionController(conn, 'shell:test', null);
    final terminal = ctl.terminal..resize(100, 30);
    await ctl.attachTerminal();
    calls.clear();

    terminal.textInput('a');
    terminal.textInput('b');
    await pumpEventQueue();
    expect(calls.map((call) => call.$1), ['terminal.input', 'terminal.input']);
    expect(calls[0].$2, {
      'id': 'shell:test',
      'data': 'YQ==',
      'cols': 100,
      'rows': 30,
    });
    expect(calls[1].$2, {'id': 'shell:test', 'data': 'Yg=='});
  });

  testWidgets('a plan is approved, or sent back with feedback, from its card', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <Map>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'permission.respond') calls.add(params as Map);
      return {};
    });
    final ctl = SessionController(conn, 's', null);
    ctl.addEvents([
      TimelineEvent.fromJson({
        'seq': 1,
        'kind': 'tool_use',
        'toolName': 'ExitPlanMode',
        'toolUseId': 't1',
        'input': {'plan': '# Plan: Add hello.txt\n\n1. Write it'},
      }),
    ]);
    PermissionRequest plan() => PermissionRequest.fromJson({
      'sessionId': 's',
      'requestId': 'p1',
      'kind': 'menu',
      'input': {
        'kind': 'plan',
        'title': 'Claude has written up a plan and is ready to execute. Would you like to proceed?',
        'selected': 1,
        'options': [
          {'number': 1, 'label': 'Yes, and use auto mode'},
          {'number': 2, 'label': 'Yes, manually approve edits'},
          {'number': 3, 'label': 'Tell Claude what to change', 'input': true},
        ],
      },
    });
    Future<void> show() => tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: PermissionCard(key: UniqueKey(), ctl: ctl, req: plan()),
        ),
      ),
    );
    await show();
    expect(find.text('Plan: Add hello.txt'), findsOneWidget);
    expect(find.text('Tell Claude what to change'), findsNothing);
    await tester.tap(find.text('승인 · 편집은 하나씩 허용'));
    await tester.pump();
    expect(calls.single, containsPair('option', 2));

    await show();
    await tester.enterText(find.byType(TextField), 'say bye');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(calls.last, containsPair('option', 3));
    expect(calls.last, containsPair('message', 'say bye'));
  });

  testWidgets('background tasks list running ones first, and show their output', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      expect(method, 'task.output');
      return {
        'task': {'id': 'b2', 'kind': 'monitor', 'command': 'tail -f log', 'running': true, 'events': 2},
        'text': 'event 1\nevent 2\n',
      };
    });
    final ctl = SessionController(conn, 's', null);
    final info = SessionInfo.fromJson({
      'id': 's',
      'state': 'working',
      'tasks': [
        {'id': 'b1', 'kind': 'shell', 'description': 'Run the build', 'status': 'completed'},
        {'id': 'b2', 'kind': 'monitor', 'command': 'tail -f log', 'running': true, 'events': 2, 'lastEvent': 'event 2'},
      ],
    });
    expect(info.runningTasks, 1);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: TaskList(ctl: ctl, tasks: info.tasks),
        ),
      ),
    );
    expect(tester.getTopLeft(find.text('tail -f log')).dy, lessThan(tester.getTopLeft(find.text('Run the build')).dy));
    expect(find.text('event 2'), findsOneWidget);
    expect(find.textContaining('완료'), findsOneWidget);
    await tester.tap(find.text('tail -f log'));
    // Spinners keep animating: step time instead of settling.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('event 1\nevent 2\n'), findsOneWidget);
    expect(find.text(r'$ tail -f log'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // stop the polling
  });

  testWidgets('a pane edge drags and double-clicks back', (tester) async {
    var moved = 0.0, ended = 0, reset = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Row(
          children: [
            const SizedBox(width: 200),
            PaneResizer(onDrag: (dx) => moved += dx, onEnd: () => ended++, onReset: () => reset++),
            const Expanded(child: SizedBox()),
          ],
        ),
      ),
    );
    await tester.drag(find.byType(PaneResizer), const Offset(60, 0));
    await tester.pumpAndSettle();
    expect(moved, closeTo(60, 20)); // less the drag slop
    expect(ended, 1);
    await tester.tap(find.byType(PaneResizer));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(PaneResizer));
    await tester.pumpAndSettle();
    expect(reset, 1);
  });

  testWidgets('agents list running ones first, with what they do', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final ctl = SessionController(_FnConn(key, (_, _) => null), 's', null);
    final info = SessionInfo.fromJson({
      'id': 's',
      'state': 'working',
      'agents': [
        {'id': 'a1', 'type': 'Explore', 'description': 'Old search', 'running': false, 'tools': 4},
        {
          'id': 'a2',
          'type': 'general-purpose',
          'description': 'Fix the tests',
          'running': true,
          'activity': 'Bash go test ./...',
          'startedAt': DateTime.now().subtract(const Duration(seconds: 75)).toIso8601String(),
        },
      ],
    });
    expect(info.runningAgents, 1);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: AgentList(ctl: ctl, agents: info.agents),
        ),
      ),
    );
    final first = tester.getTopLeft(find.text('Fix the tests')).dy;
    expect(first, lessThan(tester.getTopLeft(find.text('Old search')).dy));
    expect(find.text('Bash go test ./...'), findsOneWidget);
    expect(find.textContaining('1분 15초'), findsOneWidget);
    expect(find.text('Explore · 도구 4회'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // stop the clock
  });

  testWidgets('an opened block cut off at the top pins its header to fold it', (tester) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final out = List.generate(15, (i) => 'line $i').join('\n');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: StickyFold(
            child: ListView(
              children: [
                const SizedBox(height: 100),
                ToolRow(
                  use: ev(1, EventKind.toolUse, id: 't', name: 'Bash', input: {'command': 'seq 15'}),
                  result: ev(2, EventKind.toolResult, id: 't', text: out),
                ),
                const SizedBox(height: 2000),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('seq 15'));
    await tester.pumpAndSettle();
    expect(find.text('접기'), findsNothing); // its header is on screen

    await tester.drag(find.byType(ListView), const Offset(0, -160));
    await tester.pumpAndSettle();
    expect(find.text('접기'), findsOneWidget);

    await tester.tap(find.text('접기'));
    await tester.pumpAndSettle();
    expect(find.text('접기'), findsNothing);
    expect(find.textContaining('line 14'), findsNothing); // folded
  });
  testWidgets('an opened row stays open as new messages arrive and while scrolled away', (tester) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final out = List.generate(5, (i) => 'line $i').join('\n');
    final events = [
      ev(1, EventKind.toolUse, id: 't', name: 'Bash', input: {'command': 'seq 5'}),
      ev(2, EventKind.toolResult, id: 't', text: out),
    ];
    Future<void> show() => tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: TimelineList(
            items: buildItems(events, {
              for (final e in events)
                if (e.toolUseId != null && e.kind == EventKind.toolResult) e.toolUseId!: e,
            }),
          ),
        ),
      ),
    );
    await show();
    await tester.tap(find.text('seq 5'));
    await tester.pumpAndSettle();
    expect(find.textContaining('line 4'), findsOneWidget);

    events.add(ev(3, EventKind.assistantText, text: 'next reply'));
    await show();
    await tester.pumpAndSettle();
    expect(find.text('next reply'), findsOneWidget);
    expect(find.textContaining('line 4'), findsOneWidget);

    // Far out of sight and back.
    for (var i = 4; i < 40; i++) {
      events.add(ev(i, EventKind.assistantText, text: 'reply $i\n\n\n'));
    }
    await show();
    await tester.pumpAndSettle();
    expect(find.text('seq 5'), findsNothing);
    await tester.dragUntilVisible(find.text('seq 5'), find.bySubtype<ListView>(), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.textContaining('line 4'), findsOneWidget);
  });

  testWidgets(
    'a folded edit stays folded after new replies move it offscreen',
    (tester) async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final edit = ToolItem(
        ev(
          1,
          EventKind.toolUse,
          id: 'edit',
          name: 'Edit',
          input: {
            'file_path': 'example.dart',
            'old_string': 'oldCode()',
            'new_string': 'newCode()',
          },
        ),
        ev(2, EventKind.toolResult, id: 'edit', text: 'Done'),
      );
      Future<void> show(int replies) => tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: TimelineList(
              controller: controller,
              items: [
                edit,
                for (var i = 0; i < replies; i++)
                  UserItem(ev(i + 3, EventKind.user, text: 'Reply $i')),
              ],
            ),
          ),
        ),
      );
      final code = find.textContaining('newCode()', findRichText: true);
      await show(0);
      expect(code, findsOneWidget);
      final header = find.textContaining('example.dart', findRichText: true).hitTestable();
      await tester.tap(header.first);
      await tester.pumpAndSettle();
      expect(code, findsNothing);

      await show(50);
      await tester.pumpAndSettle();
      expect(header, findsNothing);
      await tester.dragUntilVisible(header, find.bySubtype<ListView>(), const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(header, findsOneWidget);
      expect(code, findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('background sessions list what needs you, and recent ones only', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final now = DateTime.now().toUtc();
    final conn = _FnConn(key, (method, _) {
      if (method == 'job.list') {
        return [
          {
            'id': 'aaaa1111',
            'name': 'research',
            'state': 'blocked',
            'needsYou': true,
            'needs': 'pick a plan',
            'updatedAt': now.toIso8601String(),
          },
          {
            'id': 'bbbb2222',
            'intent': 'fix the build',
            'state': 'working',
            'tempo': 'active',
            'detail': 'running tests',
            'updatedAt': now.toIso8601String(),
          },
          {
            'id': 'cccc3333',
            'name': 'old',
            'state': 'done',
            'updatedAt': now.subtract(const Duration(days: 3)).toIso8601String(),
          },
        ];
      }
      return const [];
    });
    await tester.runAsync(conn.refresh);
    expect(conn.jobs, hasLength(3));
    expect([for (final j in conn.recentJobs) j.id], ['aaaa1111', 'bbbb2222']);
    expect(jobStatus(conn.jobs[0]), SessionState.waiting);
    expect(jobStatus(conn.jobs[1]), SessionState.working);
    expect(jobStatus(conn.jobs[2]), SessionState.exited);
    expect(conn.jobTerminal(conn.jobs[0]).id, 'job:aaaa1111');

    var tapped = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Column(
            children: [for (final j in conn.recentJobs) JobRow(job: j, onTap: () => tapped++)],
          ),
        ),
      ),
    );
    expect(find.text('research'), findsOneWidget);
    expect(find.text('pick a plan'), findsOneWidget);
    expect(find.text('fix the build'), findsOneWidget);
    expect(find.text('running tests'), findsOneWidget);
    await tester.tap(find.text('research'));
    expect(tapped, 1);
  });

  testWidgets('a background session whose folder is gone says so, and is removed from its menu', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final calls = <String>[];
    final conn = _FnConn(key, (method, params) {
      calls.add(method);
      if (method == 'job.list') {
        return [
          {
            'id': 'dead0000',
            'name': 'dashboard',
            'state': 'working',
            'cwd': '/Users/me/Downloads/gone',
            'cwdProblem': 'missing',
            'updatedAt': DateTime.now().toUtc().toIso8601String(),
          },
        ];
      }
      if (method == 'job.remove') expect(params, {'id': 'dead0000'});
      return method.endsWith('.list') ? const [] : {};
    });
    await tester.runAsync(conn.refresh);
    final job = conn.jobs.single;
    expect(job.problem, '폴더가 없습니다');
    expect(jobStatus(job), SessionState.exited);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => JobRow(
              job: job,
              onTap: () => showJobTerminal(context, conn, job),
              onRemove: () => removeJob(context, conn, job),
            ),
          ),
        ),
      ),
    );
    expect(find.text('폴더가 없습니다'), findsOneWidget);
    // Opening it explains instead of starting a terminal that cannot wake.
    await tester.tap(find.text('dashboard'));
    await tester.pumpAndSettle();
    expect(find.textContaining('지워졌거나 옮겨져서'), findsOneWidget);
    expect(find.byType(TerminalPanel), findsNothing);
    Navigator.of(tester.element(find.textContaining('지워졌거나'))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('dashboard'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '삭제'));
    await tester.pumpAndSettle();
    expect(calls.last, 'job.remove');
    expect(conn.jobs, isEmpty);
  });

  test('a turn cut short before any reply shows as interrupted', () {
    final evs = [
      ev(1, EventKind.user, text: 'write an essay'),
      ev(2, EventKind.title, text: 'Essay'),
      ev(3, EventKind.user, text: 'try again'),
      ev(4, EventKind.assistantText, text: 'ok'),
    ];
    List<String> kinds(Set<int> cuts) => [
      for (final i in buildItems(evs, const {}, interrupts: cuts)) i is NoteItem ? 'cut' : '${i.seq}',
    ];
    expect(kinds(const {}), ['1', '3', '4']);
    // Recorded after the title, which shows nothing: still right after the prompt.
    expect(kinds({2}), ['1', 'cut', '3', '4']);
    expect(kinds({4}), ['1', '3', '4', 'cut']);
    expect(
      SessionInfo.fromJson({
        'id': 's',
        'interrupts': [2],
      }).interrupts,
      {2},
    );
  });

  testWidgets('an image Claude read opens from its tool row', (tester) async {
    // A 1×1 PNG.
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
    );
    final reads = <String>[];
    Future<Uint8List> read(String path, String at) async {
      reads.add('$at $path');
      return png;
    }

    TimelineEvent use(String path, String id) =>
        TimelineEvent(seq: 1, kind: EventKind.toolUse, toolName: 'Read', toolUseId: id, input: {'file_path': path});
    final ok = TimelineEvent(seq: 2, kind: EventKind.toolResult, toolUseId: 't');
    Future<void> show(String path, [String id = 't']) => tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: AttachmentScope(
            load: (_) async => Uint8List(0),
            read: read,
            child: ToolRow(key: ValueKey(id), use: use(path, id), result: ok),
          ),
        ),
      ),
    );

    await show('/w/notes.txt');
    expect(find.byTooltip('이미지 보기'), findsNothing);
    await show('/w/shot.png');
    await tester.tap(find.byTooltip('이미지 보기'));
    await tester.pumpAndSettle();
    expect(find.text('shot.png'), findsWidgets);
    expect(reads, ['t /w/shot.png']);
    // A later read of the same path fetches it again: it may have changed.
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    await show('/w/shot.png', 'u');
    await tester.tap(find.byTooltip('이미지 보기'));
    await tester.pumpAndSettle();
    expect(reads, ['t /w/shot.png', 'u /w/shot.png']);
  });
}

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

class _SlowConn extends ServerConn {
  _SlowConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final reply = Completer<dynamic>();

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) => reply.future;
}

Map<String, dynamic> _snapshot(List<int> seqs) => {
  'session': {'id': 's', 'state': 'idle', 'transcriptId': 's'},
  'events': [
    for (final n in seqs) {'seq': n, 'kind': 'assistant_text', 'text': 't$n'},
  ],
};

class _LinkCall {
  _LinkCall(this.params);
  final Map<String, dynamic> params;
  final reply = Completer<dynamic>();
}

/// A connected server whose connection can be swapped, answering each
/// call when the test says.
class _LinkConn extends ServerConn {
  _LinkConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      ) {
    status = LinkStatus.connected;
  }
  Object currentLink = Object();
  final calls = <_LinkCall>[];

  @override
  Object? get link => currentLink;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) {
    final c = _LinkCall(Map<String, dynamic>.from(params as Map));
    calls.add(c);
    return c.reply.future;
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/files_screen.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  final paths = <String>[];
  final slow = Completer<FsListing>();
  bool fail = false;
  FsListing Function(String)? listing;

  @override
  Future<FsListing> listDir(String path, {bool hidden = false, bool dirsOnly = false}) async {
    paths.add(path);
    if (listing != null) return listing!(path);
    if (path == '/app/slow') return slow.future;
    if (fail) throw StateError('offline');
    return FsListing.fromJson({
      'path': path,
      'parent': '/app',
      'entries': [
        if (path == '/app') ...[
          {'name': 'slow', 'dir': true},
          {'name': 'Lib', 'dir': true},
          {'name': 'ReadMe.md'},
        ],
      ],
    });
  }
}

Future<_Conn> _open(WidgetTester tester) async {
  final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: FilesScreen(conn: conn, root: '/app', title: 'app'),
    ),
  );
  await tester.pumpAndSettle();
  return conn;
}

Future<Completer<List<String>?>> _picker(
  WidgetTester tester, {
  String root = '/app',
  bool outside = false,
  Future<List<String>> Function(String)? searchProject,
}) async {
  final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!);
  final result = Completer<List<String>?>();
  conn.listing = (path) => FsListing.fromJson({
    'path': outside && path != root ? '/app2' : path,
    'parent': root,
    'entries': [
      if (path == root) ...[
        {'name': 'lib', 'dir': true},
        {'name': 'README.md'},
        {'name': 'notes.txt'},
      ] else
        {'name': 'main.dart'},
    ],
  });
  final nav = GlobalKey<NavigatorState>();
  await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), navigatorKey: nav, home: const Scaffold()));
  nav.currentState!
      .push<List<String>>(
        MaterialPageRoute(
          builder: (_) =>
              FilesScreen(conn: conn, root: root, title: 'app', pickFiles: true, searchProject: searchProject),
        ),
      )
      .then(result.complete);
  await tester.pumpAndSettle();
  return result;
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  for (final desktop in [true, false]) {
    testWidgets('composer inserts selected paths into the draft on ${desktop ? 'desktop' : 'phone'}', (tester) async {
      debugIsDesktop = desktop;
      addTearDown(() => debugIsDesktop = null);
      final size = desktop ? const Size(1080, 800) : const Size(375, 730);
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!);
      conn.listing = (path) => FsListing.fromJson({
        'path': path,
        'entries': [
          {'name': 'HALYARD_PLUGIN_GUIDE.md'},
          {'name': 'hello world.py'},
          {'name': '설계 "최종".md'},
        ],
      });
      final id = 'picker-$desktop';
      conn.controller(id).updateInfo(SessionInfo.fromJson({'id': id, 'cwd': '/app', 'state': 'idle'}));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SessionView(conn: conn, sessionId: id, embedded: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = tester.widget<TextField>(find.byType(TextField)).controller!;
      await tester.enterText(find.byType(TextField), '참고');
      await tester.tap(find.byTooltip('파일 첨부'));
      await tester.pumpAndSettle();
      expect(find.text('이 기기에서 선택'), findsOneWidget);
      await _tap(tester, '프로젝트 파일 선택');
      expect(find.text('현재 폴더'), findsOneWidget);
      await _tap(tester, 'HALYARD_PLUGIN_GUIDE.md');
      await _tap(tester, 'hello world.py');
      await _tap(tester, '설계 "최종".md');
      expect(input.text, '참고');
      await _tap(tester, '첨부');
      expect(input.text, r'참고 @HALYARD_PLUGIN_GUIDE.md @"hello world.py" @"설계 \"최종\".md" ');
      expect(conn.paths, ['/app']);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('project search skips stale and invalid paths, combines results with local picks', (tester) async {
    final queries = <String>[];
    final stale = Completer<List<String>>();
    final result = await _picker(
      tester,
      searchProject: (query) async {
        queries.add(query);
        if (query == 'old') return stale.future;
        return ['src/설계 노트.md', 'src/설계 노트.md', 'src/.tmp/설계.md', '../bad', '/outside', 'lib/'];
      },
    );
    await _tap(tester, 'README.md');
    await _tap(tester, 'lib');
    await _tap(tester, '현재 폴더');
    await _tap(tester, '프로젝트 전체');
    final field = find.byType(TextField);
    await tester.enterText(field, 'old');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.enterText(field, '설');
    await tester.pump(const Duration(milliseconds: 50));
    await tester.enterText(field, '설계');
    await tester.pump(const Duration(milliseconds: 250));
    stale.complete(['wrong.txt']);
    await tester.pumpAndSettle();
    expect(queries, ['old', '설계']);
    expect(find.text('wrong.txt'), findsNothing);
    expect(find.byTooltip('../bad'), findsNothing);
    expect(find.byTooltip('/outside'), findsNothing);
    expect(find.byTooltip('src/.tmp/설계.md'), findsNothing);
    expect(find.byTooltip('src/설계 노트.md'), findsOneWidget);
    expect(find.text('src'), findsOneWidget);
    await _tap(tester, '설계 노트.md');
    await tester.tap(find.byTooltip('숨김 파일 보기'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('src/.tmp/설계.md'), findsOneWidget);
    // A search can also point to the folder that's currently open.
    await tester.tap(find.text('lib').last);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    await _tap(tester, 'main.dart');
    await _tap(tester, '첨부');
    expect(await result.future, ['README.md', 'src/설계 노트.md', 'lib/main.dart']);
  });

  testWidgets('project search supports retry, then back clears it before leaving', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    var failed = false;
    final result = await _picker(
      tester,
      searchProject: (query) async {
        if (!failed) {
          failed = true;
          throw StateError('offline');
        }
        return ['other/file.dart'];
      },
    );
    await _tap(tester, '현재 폴더');
    await _tap(tester, '프로젝트 전체');
    await tester.enterText(find.byType(TextField), 'file');
    await tester.pumpAndSettle();
    expect(find.text('프로젝트를 검색하지 못했습니다'), findsOneWidget);
    await _tap(tester, '다시 시도');
    await _tap(tester, 'file.dart');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(result.isCompleted, isFalse);
    expect(find.text('README.md'), findsOneWidget);
    await _tap(tester, '첨부');
    expect(await result.future, ['other/file.dart']);
  });

  for (final root in ['/app', r'C:\work\app', '/']) {
    testWidgets('select, review and confirm files across folders under $root', (tester) async {
      final result = await _picker(tester, root: root);
      expect(find.byType(FileDropZone), findsNothing);
      expect(find.byTooltip('이 폴더에 올리기'), findsNothing);
      expect(find.byTooltip('내려받기'), findsNothing);
      await _tap(tester, 'README.md');
      await _tap(tester, 'notes.txt');
      await _tap(tester, 'lib');
      await _tap(tester, 'main.dart');
      await _tap(tester, '3개 선택');
      expect(find.text('lib/main.dart'), findsOneWidget);
      await tester.tap(find.byTooltip('선택 해제').at(1));
      await tester.pumpAndSettle();
      await _tap(tester, '닫기');
      expect(find.text('2개 선택'), findsOneWidget);
      expect(result.isCompleted, isFalse);
      await _tap(tester, '첨부');
      expect(await result.future, ['README.md', 'lib/main.dart']);
    });
  }

  testWidgets('out-of-root response rejected, backing out cancels selection', (tester) async {
    final result = await _picker(tester, outside: true);
    await _tap(tester, 'README.md');
    await _tap(tester, 'lib');
    expect(find.text('폴더를 열지 못했습니다'), findsOneWidget);
    expect(find.text('main.dart'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(await result.future, isNull);
  });

  testWidgets('find, filter locally, escape and open the only match', (tester) async {
    final conn = await _open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await tester.enterText(field, 'readme');
    await tester.pumpAndSettle();
    expect(find.text('ReadMe.md'), findsOneWidget);
    expect(find.text('slow'), findsNothing);
    await tester.enterText(field, 'missing');
    await tester.pumpAndSettle();
    expect(find.text('일치하는 파일이나 폴더가 없습니다'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('slow'), findsOneWidget);
    expect(conn.paths, ['/app']);
    await tester.enterText(field, 'lib');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(conn.paths.last, '/app/Lib');
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('빈 폴더'), findsOneWidget);
  });

  testWidgets('retry failed child and ignore slower previous navigation', (tester) async {
    final conn = await _open(tester);
    await tester.tap(find.text('slow'));
    await tester.pump();
    conn.fail = true;
    await tester.tap(find.text('Lib'));
    await tester.pumpAndSettle();
    expect(find.text('폴더를 열지 못했습니다'), findsOneWidget);
    conn.fail = false;
    await tester.tap(find.text('다시 시도'));
    await tester.pumpAndSettle();
    expect(conn.paths, ['/app', '/app/slow', '/app/Lib', '/app/Lib']);
    conn.slow.complete(FsListing(path: '/app/slow', entries: []));
    await tester.pumpAndSettle();
    expect(find.text('Lib'), findsOneWidget);
    expect(find.text('slow'), findsNothing);
  });
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/server_folder_picker.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'test', name: 'test', url: '', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 'test',
        onProfileChanged: () async {},
      ) {
    info = ServerInfo.fromJson({'home': '/home', 'projectsDir': '/home/Pjs'});
  }
  final requests = <Map>[];
  final added = <Map>[];
  final slow = Completer<Map>();

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'github.status') return {'loggedIn': false};
    if (method == 'project.add') {
      added.add(params as Map);
      return {'id': 'new', 'path': params['path']};
    }
    if (method != 'fs.list') return [];
    final request = params as Map;
    requests.add(request);
    final path = request['path'] as String;
    if (path == '/home/Pjs/slow') return slow.future;
    if (path == '/wrong') throw StateError('Missing folder');
    return {
      'path': path,
      'parent': path == '/home/Pjs' ? '/home' : '/home/Pjs',
      'entries': [
        if (path == '/home/Pjs') ...[
          {'name': 'Alpha', 'dir': true, 'git': true},
          {'name': 'beta', 'dir': true},
          {'name': 'slow', 'dir': true},
          if (request['showHidden'] == true) {'name': '.secret', 'dir': true},
          // Legacy servers may still return files.
          {'name': 'README.md', 'dir': false},
        ],
      ],
    };
  }
}

Future<(_Conn, Future<AddedProject?>)> _open(WidgetTester tester, {bool phone = false, Size? screen}) async {
  debugIsDesktop = !phone;
  addTearDown(() => debugIsDesktop = null);
  final size = screen ?? (phone ? const Size(360, 700) : const Size(1024, 768));
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!);
  final nav = GlobalKey<NavigatorState>();
  await tester.pumpWidget(MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.light), home: const Scaffold()));
  final result = showAddProjectDialog(nav.currentContext!, conn);
  await tester.pumpAndSettle();
  await _tap(tester, find.text('서버 폴더'));
  return (conn, result);
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('search and navigate while a landscape phone keyboard covers half of the dialog', (tester) async {
    final (conn, _) = await _open(tester, phone: true, screen: const Size(740, 360));
    final field = find.byType(TextField);
    await tester.enterText(field, 'beta');
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 180);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, 'beta');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(conn.requests.last['path'], '/home/Pjs/beta');
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.text('/home/Pjs/beta'), findsOneWidget);
  });

  testWidgets('standalone save picker still fits with a keyboard on a short phone screen', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    const size = Size(720, 320);
    await tester.binding.setSurfaceSize(size);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(
          appBar: AppBar(),
          body: ServerFolderPicker(conn: conn, saveAs: 'guide.md', onPick: (_, {required create}) async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'alpha');
    tester.view.viewInsets = const FakeViewPadding(bottom: 180);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('여기에 저장'));
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.text('여기에 저장')).dy, lessThanOrEqualTo(140));
    expect(find.text('Alpha'), findsOneWidget);
  });

  testWidgets('search, Git filter, history, hidden and fast add', (tester) async {
    final (conn, result) = await _open(tester);
    expect(conn.requests.single['dirsOnly'], true);
    expect(find.text('README.md'), findsNothing);
    await _tap(tester, find.byTooltip('Git 저장소만 보기'));
    expect(find.text('beta'), findsNothing);
    await tester.enterText(find.byType(TextField), 'alp');
    await tester.pumpAndSettle();
    expect(find.text('Alpha'), findsOneWidget);
    expect(conn.requests, hasLength(1));
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('/home/Pjs/Alpha'), findsOneWidget);
    expect(find.text('하위 폴더가 없습니다'), findsOneWidget);
    await _tap(tester, find.byTooltip('뒤로'));
    expect(find.text('alp'), findsOneWidget);
    expect(find.byTooltip('모든 폴더 보기'), findsOneWidget);
    await _tap(tester, find.byTooltip('앞으로'));
    await _tap(tester, find.byTooltip('상위 폴더'));
    await _tap(tester, find.byTooltip('검색 지우기'));
    await _tap(tester, find.byTooltip('모든 폴더 보기'));
    await _tap(tester, find.byTooltip('숨김 폴더 보기'));
    expect(find.text('.secret'), findsOneWidget);
    await _tap(tester, find.descendant(of: find.widgetWithText(ListTile, 'beta'), matching: find.text('추가')));
    expect((await result)?.project.path, '/home/Pjs/beta');
    expect(conn.added.single['create'], false);
  });

  testWidgets('mobile bookmarks survive profile save and back restores the browser', (tester) async {
    final (conn, result) = await _open(tester, phone: true);
    await _tap(tester, find.text('Alpha'));
    await _tap(tester, find.byTooltip('즐겨찾기에 추가'));
    expect(ServerProfile.fromJson(conn.profile.toJson()).folderBookmarks, {'/home/Pjs/Alpha'});
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('/home/Pjs'), findsOneWidget);
    await _tap(tester, find.byTooltip('바로가기'));
    await _tap(tester, find.text('Alpha').last);
    expect(find.text('/home/Pjs/Alpha'), findsOneWidget);
    await _tap(tester, find.byTooltip('바로가기'));
    await _tap(tester, find.byTooltip('즐겨찾기에서 삭제'));
    expect(find.byTooltip('즐겨찾기에서 삭제'), findsNothing);
    await _tap(tester, find.text('닫기').last);
    expect(conn.profile.toJson().containsKey('folderBookmarks'), isFalse);
    await _tap(tester, find.text('이 폴더 추가'));
    expect((await result)?.project.path, '/home/Pjs/Alpha');
  });

  testWidgets('latest navigation wins, absolute and relative path editing and new folder', (tester) async {
    final (conn, result) = await _open(tester);
    await tester.tap(find.text('slow'));
    await tester.pump();
    await _tap(tester, find.text('beta'));
    conn.slow.complete({'path': '/home/Pjs/slow', 'entries': []});
    await tester.pumpAndSettle();
    expect(find.text('/home/Pjs/beta'), findsOneWidget);
    await _tap(tester, find.text('/home/Pjs/beta'));
    await tester.enterText(find.byType(TextField), '/wrong');
    await _tap(tester, find.byTooltip('이동'));
    expect(find.textContaining('Missing folder'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'child');
    await _tap(tester, find.byTooltip('이동'));
    expect(find.text('/home/Pjs/beta/child'), findsOneWidget);
    await _tap(tester, find.text('새 폴더'));
    await tester.enterText(find.byType(TextField).last, 'my project');
    await _tap(tester, find.text('만들기'));
    expect((await result)?.project.path, '/home/Pjs/beta/child/my project');
    expect(conn.added.single['create'], true);
  });

  testWidgets('keyboard shortcuts focus search and path, Escape leaves the picker open', (tester) async {
    await _open(tester);
    for (final key in [LogicalKeyboardKey.keyF, LogicalKeyboardKey.keyL]) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      final input = tester.widget<TextField>(find.byType(TextField));
      expect(input.focusNode!.hasFocus, isTrue);
      if (key == LogicalKeyboardKey.keyF) {
        await tester.enterText(find.byType(TextField), 'zzz');
        await tester.pumpAndSettle();
        expect(find.text('검색 결과가 없습니다'), findsOneWidget);
      } else {
        expect(input.controller!.text, '/home/Pjs');
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(ServerFolderPicker), findsOneWidget);
      expect(find.text('Alpha'), findsOneWidget);
    }
  });
}

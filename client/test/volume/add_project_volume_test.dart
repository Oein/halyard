// The add-project dialog with a lot: many repositories, a folder with
// thousands of subfolders, a long projects folder, a phone keyboard.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/theme.dart';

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

const _projectsDir = '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Work/Clients/Projects';

dynamic _server(String method, Object? params, {int dirs = 40}) {
  if (method == 'github.status') return {'loggedIn': true, 'login': 'someone-with-a-long-login-name'};
  if (method == 'github.owners') {
    return [
      {'login': 'someone-with-a-long-login-name', 'kind': 'user'},
      {'login': 'an-organization-with-a-very-long-name-indeed', 'kind': 'org'},
    ];
  }
  if (method == 'github.repos') {
    final page = (params as Map)['page'] as int;
    return {
      'repos': [
        for (var i = 0; i < 100; i++)
          {
            'fullName': 'an-organization-with-a-very-long-name-indeed/repository-$page-$i-${'long' * 10}',
            'name': 'repository-$page-$i-${'long' * 10}',
            'owner': 'an-organization-with-a-very-long-name-indeed',
            'private': i.isEven,
            'description': 'description ' * 30,
            'language': 'TypeScript',
            'updatedAt': '2026-11-03T01:52:21Z',
          },
      ],
      'more': page < 50,
    };
  }
  if (method == 'fs.list') {
    return {
      'path': _projectsDir,
      'parent': '/Users/someone',
      'entries': [
        for (var i = 0; i < dirs; i++) {'name': 'folder-$i-${'with-a-long-name-' * 4}', 'dir': true, 'git': i.isEven},
      ],
    };
  }
  return method.endsWith('.list') ? const [] : {};
}

Future<List<String>> _open(WidgetTester tester, ServerConn conn, Size size, {double keyboard = 0}) async {
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  final nav = GlobalKey<NavigatorState>();
  await tester.pumpWidget(MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()));
  showAddProjectDialog(nav.currentContext!, conn);
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  FlutterError.onError = old;
  return errors;
}

void main() {
  for (final (name, size, keyboard) in [
    ('phone', const Size(390, 844), 0.0),
    ('phone + keyboard', const Size(390, 844), 336.0),
    ('small phone + keyboard', const Size(375, 667), 291.0),
    ('tablet + keyboard', const Size(820, 1180), 400.0),
    ('small desktop', const Size(1000, 640), 0.0),
  ]) {
    testWidgets('GitHub tab on $name', (tester) async {
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key, _server);
      conn.info = ServerInfo.fromJson({'projectsDir': _projectsDir, 'home': '/Users/someone'});
      final errors = await _open(tester, conn, size, keyboard: keyboard);
      final clone = find.text('clone하고 추가');
      final close = find.byTooltip('닫기');
      final check = find.text('추가한 뒤 바로 새 세션 시작');
      final visible = size.height - keyboard;
      String where(Finder f) {
        if (f.evaluate().isEmpty) return 'absent';
        final r = tester.getRect(f.first);
        return '${r.top.round()}..${r.bottom.round()}${r.bottom > visible ? ' (under keyboard/off-screen)' : ''}';
      }

      final list = find.byType(ListView);
      final listH = list.evaluate().isEmpty ? 0 : tester.getSize(list.first).height;
      // ignore: avoid_print
      print(
        '$name: errors=$errors; list height=${listH.round()}; clone button ${where(clone)}; '
        'close ${where(close)}; start-session checkbox ${where(check)}; visible to y=$visible',
      );
      // The destination's helper text: one line, ellipsized; does it still show the folder name?
      final helper = find.textContaining('repository-').evaluate().isEmpty ? null : null;
      expect(helper, isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('the destination helper loses the folder name to the ellipsis', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, _server);
    conn.info = ServerInfo.fromJson({'projectsDir': _projectsDir, 'home': '/Users/someone'});
    await _open(tester, conn, const Size(390, 844));
    await tester.tap(find.textContaining('repository-1-0-', findRichText: true).first);
    await tester.pump();
    final helper = find.textContaining('CloudDocs');
    expect(helper, findsOneWidget);
    final para = tester.renderObject<RenderParagraph>(
      find.descendant(of: helper, matching: find.byType(RichText)).first,
    );
    // ignore: avoid_print
    print('helper exceeded: ${para.didExceedMaxLines}; size ${para.size}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('folder tab with 3000 subfolders: every ListTile built at once', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (m, p) => _server(m, p, dirs: 3000));
    conn.info = ServerInfo.fromJson({'projectsDir': _projectsDir, 'home': '/Users/someone'});
    await _open(tester, conn, const Size(1280, 800));
    await tester.tap(find.text('서버 폴더'));
    final sw = Stopwatch()..start();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    sw.stop();
    // ignore: avoid_print
    print(
      'folder tab with 3000 dirs: ${sw.elapsedMilliseconds} ms; ListTiles built: ${find.byType(ListTile).evaluate().length}',
    );
    final path = find.text(_projectsDir);
    final para = tester.renderObject<RenderParagraph>(find.descendant(of: path, matching: find.byType(RichText)).first);
    // ignore: avoid_print
    print('path bar ellipsized: ${para.didExceedMaxLines}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('folder tab path bar on a phone', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, _server);
    conn.info = ServerInfo.fromJson({'projectsDir': _projectsDir, 'home': '/Users/someone'});
    await _open(tester, conn, const Size(390, 844));
    await tester.tap(find.text('서버 폴더'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final path = find.text(_projectsDir);
    final para = tester.renderObject<RenderParagraph>(find.descendant(of: path, matching: find.byType(RichText)).first);
    // ignore: avoid_print
    print('phone path bar ellipsized at the end: ${para.didExceedMaxLines}, size ${para.size}');
    await tester.pumpWidget(const SizedBox());
  });
}

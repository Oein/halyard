// Files browser / folder picker opened on a huge directory (node_modules/.pnpm,
// a cache with many thousand entries).
//
// The first frame is fine: both lists are lazy. But neither list has a fixed
// item extent, so a jump (dragging the desktop scrollbar thumb to the end or
// back to the top, a scroll-to-top) makes the RenderSliverList build and lay
// out every row between the old and new offset in a single frame. With a few
// thousand entries that is a multi-second freeze. Rows in the files browser
// are a fixed 34px, so `itemExtent: 34` (or `prototypeItem`) makes the jump
// O(visible rows).
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/files_screen.dart';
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

const _root = '/srv/app/node_modules/.pnpm';

Map<String, dynamic> _listing(int n, {bool allDirs = false}) => {
  'path': _root,
  'parent': '/srv/app/node_modules',
  'entries': [
    for (var i = 0; i < n; i++)
      {'name': '@scope+package-name-$i@1.2.3_peer-dep@4.5.6', 'dir': allDirs || i < n ~/ 2, 'size': 4096 * i},
  ],
};

Future<void> _size(WidgetTester tester, Size size, [double keyboard = 0]) async {
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  debugIsDesktop = size.width > 900;
  addTearDown(() => debugIsDesktop = null);
}

/// Runs [body] with layout errors collected instead of thrown, and restores
/// the handler before any expectation on them.
Future<List<String>> _collect(Future<void> Function() body) async {
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await body();
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

void _hittable(WidgetTester tester, Finder f, double visibleBottom) {
  expect(f, findsWidgets);
  final r = tester.getRect(f.first);
  expect(r.bottom, lessThanOrEqualTo(visibleBottom + 0.5), reason: '$f below the visible area: $r');
  final hit = tester.hitTestOnBinding(r.center);
  final target = tester.renderObject(f.first);
  expect(hit.path.any((e) => e.target == target), isTrue, reason: '$f not hit-testable');
}

/// Jumps the list to its end and back to the top, one frame each, and
/// returns the slowest frame in milliseconds.
Future<int> _jumps(WidgetTester tester, Finder scrollable, String label) async {
  final s = tester.state<ScrollableState>(scrollable);
  final sw = Stopwatch()..start();
  s.position.jumpTo(s.position.maxScrollExtent);
  await tester.pump();
  final toEnd = sw.elapsedMilliseconds;
  sw.reset();
  s.position.jumpTo(0);
  await tester.pump();
  final toTop = sw.elapsedMilliseconds;
  // ignore: avoid_print
  print('$label: jump to end ${toEnd}ms, back to top ${toTop}ms');
  return toEnd > toTop ? toEnd : toTop;
}

void main() {
  testWidgets('files browser, 100k entries, phone + keyboard: lazy first frame, header reachable', (tester) async {
    await _size(tester, const Size(390, 844), 336);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final big = _listing(100000);
    final conn = _FnConn(key, (m, p) => m == 'fs.list' ? big : {});
    final errors = await _collect(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: FilesScreen(conn: conn, root: _root, title: 'app'),
        ),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    });
    expect(errors, isEmpty);
    final rows =
        find.byIcon(Icons.download_outlined).evaluate().length + find.byIcon(Icons.chevron_right).evaluate().length;
    expect(rows, lessThan(200), reason: 'rows must be built lazily, got $rows');
    _hittable(tester, find.byTooltip('이 폴더에 올리기'), 844 - 336);
    _hittable(tester, find.byTooltip('새로 고침'), 844 - 336);
    await tester.pumpWidget(const SizedBox());
  });

  for (final (name, size) in [('desktop', const Size(1280, 800)), ('small desktop', const Size(1000, 640))]) {
    testWidgets('files browser, 3000 entries, $name: scrollbar jump to the end does not build every row', (
      tester,
    ) async {
      await _size(tester, size);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final big = _listing(3000);
      final conn = _FnConn(key, (m, p) => m == 'fs.list' ? big : {});
      final errors = await _collect(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: FilesScreen(conn: conn, root: _root, title: 'app'),
          ),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      });
      expect(errors, isEmpty);
      final list = find.byType(Scrollable).last;
      final worst = await _jumps(tester, list, 'files $name');
      final s = tester.state<ScrollableState>(list);
      s.position.jumpTo(s.position.maxScrollExtent);
      await tester.pump();
      final lastShown = find.textContaining('package-name-2999@').evaluate().length;
      await tester.pumpWidget(const SizedBox());
      expect(lastShown, 1, reason: 'the last entry is reachable');
      // A fixed-extent list does this in tens of milliseconds even in a debug
      // test; the current list lays out all 3000 rows (seconds).
      expect(worst, lessThan(1500), reason: 'a jump laid out every row in between (${worst}ms for one frame)');
    });
  }

  testWidgets('folder picker, 1500 subfolders, desktop: jump to the end does not build every tile', (tester) async {
    await _size(tester, const Size(1280, 800));
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final big = _listing(1500, allDirs: true);
    final conn = _FnConn(key, (m, p) {
      if (m == 'fs.list') return big;
      if (m == 'github.status') return {'loggedIn': false};
      return m.endsWith('.list') ? const [] : {};
    });
    conn.info = ServerInfo.fromJson({'projectsDir': _root, 'home': '/srv'});
    final nav = GlobalKey<NavigatorState>();
    final errors = await _collect(() async {
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()),
      );
      showAddProjectDialog(nav.currentContext!, conn);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.tap(find.text('서버 폴더'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    });
    expect(errors, isEmpty);
    final tiles = find.byType(ListTile).evaluate().length;
    expect(tiles, lessThan(200), reason: 'tiles must be built lazily, got $tiles');
    _hittable(tester, find.text('이 폴더 추가'), 800);
    final list = find.ancestor(of: find.byType(ListTile).first, matching: find.byType(Scrollable)).first;
    final worst = await _jumps(tester, list, 'folder picker');
    await tester.pumpWidget(const SizedBox());
    expect(worst, lessThan(1500), reason: 'a jump laid out every tile in between (${worst}ms for one frame)');
  });
}

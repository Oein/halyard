// Files browser on a phone: back goes up a folder before it closes, and a
// previewed source file fills the page's width.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/downloads.dart';
import 'package:remote_cl/platform/notifications.dart';
import 'package:remote_cl/state/notices.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/attachments.dart';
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

/// Android's side of a download: an ongoing notification, and what stays
/// of it.
class _TransferNotifications extends Notifications {
  final log = <String>[];

  @override
  bool get supported => true;
  @override
  bool get keepsTransfers => true;
  @override
  Future<void> init({void Function(String payload)? onTap}) async {}
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<void> show({required int id, required String title, required String body, String? payload}) async {}

  @override
  Future<void> showTransfer({required String title, required String body, double? done}) async =>
      log.add('show $title | $body | ${done == null ? '?' : (done * 100).floor()}');
  @override
  Future<void> endTransfer() async => log.add('end');
  @override
  Future<void> tellTransfer({required String title, required String body}) async => log.add('tell $title | $body');
}

Future<void> _phone(WidgetTester tester) async {
  debugIsDesktop = false;
  const size = Size(390, 844);
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  tearDown(() => debugIsDesktop = null);

  testWidgets('files: system back goes up a folder, then leaves at the root', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      final path = (params as Map)['path'] as String;
      if (path == '/srv/app') {
        return {
          'path': '/srv/app',
          'parent': '/srv',
          'entries': [
            {'name': 'lib', 'dir': true, 'size': 0},
          ],
        };
      }
      return {
        'path': '/srv/app/lib',
        'parent': '/srv/app',
        'entries': [
          {'name': 'main.dart', 'dir': false, 'size': 10},
        ],
      };
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
    await tester.tap(find.text('lib'));
    await _settle(tester);
    expect(find.text('main.dart'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(FilesScreen), findsOneWidget, reason: 'back from a subfolder stays in the browser');
    expect(find.text('lib'), findsWidgets);
    expect(find.text('main.dart'), findsNothing);

    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(FilesScreen), findsNothing, reason: 'back at the root closes the browser');
  });

  testWidgets('preview: Android stops after the binary header and offers download and share', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final data = Uint8List(firstPiece + 5);
    final offsets = <int>[];
    final conn = _FnConn(key, (method, params) {
      if (method == 'fs.read') {
        final offset = (params as Map)['offset'] as int;
        offsets.add(offset);
        final end = offset == 0 ? firstPiece : data.length;
        return {'size': data.length, 'data': base64Encode(Uint8List.sublistView(data, offset, end))};
      }
      return {
        'path': '/srv/app',
        'parent': '/srv',
        'entries': [
          {'name': 'archive.bin', 'dir': false, 'size': data.length},
        ],
      };
    });
    final save = Downloads.save;
    addTearDown(() => Downloads.save = save);
    final saved = <String, int>{};
    Downloads.save = (name, bytes) async {
      saved[name] = bytes.length;
      return SavedDownload(name);
    };
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
    ));
    await _settle(tester);
    await tester.tap(find.text('archive.bin'));
    await _settle(tester);

    expect(find.text('미리 볼 수 없는 파일입니다'), findsOneWidget);
    expect(find.byTooltip('공유'), findsOneWidget);
    expect(offsets, [0]);

    await tester.tap(find.text('내려받기'));
    await _settle(tester);
    expect(offsets, [0, 0, firstPiece]);
    expect(saved, {'archive.bin': data.length});
  });

  testWidgets('files: a download goes straight to the Downloads folder, and says so at the top', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final data = utf8.encode('void main() {}');
    final conn = _FnConn(key, (method, params) {
      if (method == 'fs.read') return {'size': data.length, 'data': base64Encode(data)};
      return {
        'path': '/srv/app',
        'parent': '/srv',
        'entries': [
          {'name': 'main.dart', 'dir': false, 'size': data.length},
        ],
      };
    });
    final saved = <String, List<int>>{};
    final real = Downloads.save;
    addTearDown(() => Downloads.save = real);
    // Taken already: the folder gave it another name.
    Downloads.save = (name, bytes) async {
      saved[name] = bytes;
      return const SavedDownload('main (1).dart');
    };
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
        ),
      ),
    );
    await _settle(tester);
    await tester.tap(find.byTooltip('내려받기'));
    await _settle(tester);

    expect(saved, {'main.dart': data});
    const said = '다운로드 폴더에 저장했습니다: main (1).dart';
    expect(notices.entries.single.value.text, said);
    // Nothing at the bottom, where a phone's composer is.
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.getRect(find.text(said)).bottom, lessThan(844 / 3));
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(find.text(said), findsNothing);
    expect(notices.entries.single.value.text, said);
  });

  testWidgets('files: the app bar\'s back leaves at once, from however deep', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      final path = (params as Map)['path'] as String;
      return {
        'path': path,
        'parent': path.substring(0, path.lastIndexOf('/')),
        'entries': [
          {'name': 'lib', 'dir': true, 'size': 0},
        ],
      };
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
    await tester.tap(find.text('lib'));
    await _settle(tester);
    // The row, under the crumb of the same name.
    await tester.tap(find.text('lib').last);
    await _settle(tester);
    expect(find.text('lib'), findsNWidgets(3), reason: 'two folders down: two crumbs and the row');

    // The arrow beside the path is what goes up a folder.
    await tester.tap(find.byTooltip('상위 폴더'));
    await _settle(tester);
    expect(find.byType(FilesScreen), findsOneWidget);
    expect(find.text('lib'), findsNWidgets(2));

    await tester.tap(find.byType(BackButton));
    await _settle(tester);
    expect(find.byType(FilesScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('files: Android shows a long download in a notification and keeps at it out of sight', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final data = Uint8List(transferPiece + 5);
    final rest = Completer<void>();
    final conn = _FnConn(key, (method, params) async {
      if (method == 'fs.read') {
        final offset = (params as Map)['offset'] as int;
        if (offset > 0) await rest.future;
        final end = offset == 0 ? transferPiece : data.length;
        return {'size': data.length, 'data': base64Encode(Uint8List.sublistView(data, offset, end))};
      }
      return {
        'path': '/srv/app',
        'parent': '/srv',
        'entries': [
          {'name': 'big.bin', 'dir': false, 'size': data.length},
          {'name': 'small.txt', 'dir': false, 'size': 4},
        ],
      };
    });
    final system = _TransferNotifications();
    final realNotifications = Notifications.instance;
    Notifications.instance = system;
    addTearDown(() => Notifications.instance = realNotifications);
    final saved = <String, int>{};
    final realSave = Downloads.save;
    addTearDown(() => Downloads.save = realSave);
    Downloads.save = (name, bytes) async {
      saved[name] = bytes.length;
      return SavedDownload(name);
    };
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    final showFiles = ValueNotifier(true);
    addTearDown(showFiles.dispose);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: ValueListenableBuilder(
            valueListenable: showFiles,
            builder: (context, visible, _) => visible
                ? FilesScreen(conn: conn, root: '/srv/app', title: 'app')
                : const SizedBox(),
          ),
        ),
      ),
    );
    await _settle(tester);

    await tester.tap(find.byTooltip('내려받기').first);
    await _settle(tester);
    // Up from the start, then with how far it is and how fast it goes.
    expect(system.log.first, 'show big.bin 내려받는 중 | 1.0 MB | ?');
    expect(system.log, hasLength(2));
    expect(system.log.last, matches(RegExp(r'^show big\.bin 내려받는 중 \| 99% · 1\.0 MB / 1\.0 MB · .+/s \| 99$')));
    // In the page too, beside the bar.
    expect(find.textContaining('1.0 MB / 1.0 MB · '), findsWidgets);

    // The rest arrives with the app out of sight: the notification that
    // was kept up goes, and one that stays tells what came of it.
    showFiles.value = false;
    await _settle(tester);
    expect(notices.entries.any((entry) => entry.value.progress != null), isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    rest.complete();
    await _settle(tester);
    expect(saved, {'big.bin': data.length});
    expect(system.log.skip(2), ['end', 'tell big.bin | 다운로드 폴더에 저장했습니다 · 1.0 MB']);

    // Small downloads also post a completion notification in the foreground.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    showFiles.value = true;
    await _settle(tester);
    system.log.clear();
    await tester.pump(const Duration(seconds: 4));
    await tester.tap(find.byTooltip('내려받기').last);
    await _settle(tester);
    expect(saved.keys, ['big.bin', 'small.txt']);
    expect(system.log.first, 'show small.txt 내려받는 중 | 4 B | ?');
    expect(system.log[system.log.length - 2], 'end');
    expect(system.log.last, startsWith('tell small.txt | 다운로드 폴더에 저장했습니다'));
    await tester.pumpWidget(NoticeScope(store: notices, child: const SizedBox()));
    expect(notices.entries.map((entry) => entry.value.text), containsAll([
      '다운로드 폴더에 저장했습니다: big.bin',
      '다운로드 폴더에 저장했습니다: small.txt',
    ]));
  });

  testWidgets('files: an upload goes on after the page is left, and tells what came of it', (tester) async {
    await _phone(tester);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final written = <String>[];
    final first = Completer<void>();
    final conn = _FnConn(key, (method, params) async {
      final p = params as Map;
      if (method == 'fs.write') {
        if (written.isEmpty) await first.future;
        written.add(p['path'] as String);
        // One is there already: no one is left to ask about replacing it.
        if ((p['path'] as String).endsWith('c.txt')) throw RpcException('conflict', 'exists');
        return {'path': p['path'], 'size': 3};
      }
      return {'path': '/srv/app', 'parent': '/srv', 'entries': const []};
    });
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
    tester.widget<FileDropZone>(find.byType(FileDropZone)).onFiles([
      for (final name in ['a.txt', 'b.txt', 'c.txt']) UploadSource.bytes(name, Uint8List.fromList([1, 2, 3])),
    ]);
    await _settle(tester);
    expect(written, isEmpty);

    // Off to another server, the first file still on its way.
    await tester.tap(find.byType(BackButton));
    await _settle(tester);
    expect(find.byType(FilesScreen), findsNothing);
    first.complete();
    await _settle(tester);
    expect(written, ['/srv/app/a.txt', '/srv/app/b.txt', '/srv/app/c.txt']);
    expect(notices.entries.single.value.text, '2개를 올렸고 1개 파일을 올리지 못했습니다: c.txt');
  });

  testWidgets('preview: a file of short lines fills the width', (tester) async {
    await _phone(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showAttachment(context, 'a.go', () async => utf8.encode('package a\n\nfunc f() {}\n')),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
    final scroll = tester.getSize(find.byType(SingleChildScrollView));
    expect(scroll.width, 390);
  });
}

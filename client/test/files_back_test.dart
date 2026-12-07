// Files browser on a phone: back goes up a folder before it closes, and a
// previewed source file fills the page's width.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/downloads.dart';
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
                  MaterialPageRoute(builder: (_) => FilesScreen(conn: conn, root: '/srv/app', title: 'app')),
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

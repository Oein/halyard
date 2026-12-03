// Files browser on a phone: back goes up a folder before it closes, and a
// previewed source file fills the page's width.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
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

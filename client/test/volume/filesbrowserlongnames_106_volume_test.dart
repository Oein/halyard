// Files browser on a phone: many files that share a long prefix (macOS
// simulator screenshots) differ only near the end of the name. The row
// ellipsizes at the end, so there must be some way to read the full name.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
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

void main() {
  tearDown(() => debugIsDesktop = null);

  testWidgets('files: screenshots sharing a long prefix on a phone can be told apart', (tester) async {
    debugIsDesktop = false;
    const size = Size(390, 844);
    await tester.binding.setSurfaceSize(size);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final names = [
      for (var i = 0; i < 40; i++)
        'Simulator Screenshot - iPhone 16 Pro - 2026-12-01 at 10.23.${i.toString().padLeft(2, '0')}.png',
    ];
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      if (method == 'fs.list') {
        return {
          'path': '/srv/app/shots',
          'parent': '/srv/app',
          'entries': [
            for (final n in names) {'name': n, 'dir': false, 'size': 812345},
          ],
        };
      }
      return {};
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: FilesScreen(conn: conn, root: '/srv/app', title: 'app'),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    final first = find.text(names[0]);
    expect(first, findsOneWidget);
    // The name really is cut: the part that tells the files apart is hidden.
    final para = tester.renderObject<RenderParagraph>(find.descendant(of: first, matching: find.byType(RichText)));
    expect(para.didExceedMaxLines, isTrue, reason: 'precondition: the name is ellipsized on a 390px phone');

    // There must be some way to read the full name on the row: a tooltip
    // (long-press on a phone) carrying it.
    expect(
      find.byTooltip(names[0]),
      findsOneWidget,
      reason: 'an ellipsized file name has no tooltip, so files differing only in their suffix look the same',
    );

    // And long-pressing the row shows it.
    await tester.longPress(first);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(names[0]), findsNWidgets(2), reason: 'long-press shows the full name');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });
}

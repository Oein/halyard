// Dropping dozens of files into a folder where they all already exist: the
// files browser should ask about the conflicts once (a list with replace-all /
// skip), not open one confirm dialog per file.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/files_screen.dart';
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

  int writes = 0;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'fs.list') {
      return {
        'path': '/p',
        'entries': [
          for (var i = 0; i < 30; i++) {'name': 'file-$i.txt', 'size': 10},
        ],
      };
    }
    return method.endsWith('.list') ? const [] : {};
  }

  @override
  Future<void> writeFile(
    String path,
    UploadSource src, {
    bool overwrite = false,
    String? expectedSha256,
    String? uploadId,
    void Function(TransferProgress at)? progress,
  }) async {
    writes++;
    if (!overwrite) throw RpcException('conflict', 'exists');
  }
}

Future<_Conn> _pump(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: FilesScreen(conn: conn, root: '/p', title: 'p'),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
  final zone = tester.widget<FileDropZone>(find.byType(FileDropZone));
  zone.onFiles([
    for (var i = 0; i < 30; i++) UploadSource.bytes('file-$i.txt', Uint8List.fromList([1, 2, 3])),
  ]);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 300));
  return conn;
}

void main() {
  testWidgets('30 conflicting files ask once, not once per file', (tester) async {
    await _pump(tester);
    var dialogs = 0;
    // Answer every dialog that comes up with the destructive choice, the way
    // the user would have to; count how many times they are asked.
    for (var i = 0; i < 40; i++) {
      if (find.byType(AlertDialog).evaluate().isEmpty) break;
      dialogs++;
      final replace = find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton));
      await tester.tap(replace.first);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(dialogs, lessThanOrEqualTo(1), reason: 'one conflict dialog per file: $dialogs dialogs for 30 files');
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });
}

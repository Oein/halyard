// The / list with thousands of commands, walked with the arrow keys on a
// desktop: the selected row must always be fully inside the list's viewport,
// not cut off at the bottom edge by the list's 4px top padding.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

final commands = [
  for (var i = 0; i < 3000; i++) {'name': 'cmd$i', 'description': 'Command number $i'},
];

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'session.commands') return commands;
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

var _ids = 0;

void main() {
  for (final size in [const Size(1280, 800), const Size(1000, 640)]) {
    final name = '${size.width.toInt()}x${size.height.toInt()}';
    testWidgets('arrow keys keep the selected command fully visible ($name)', (tester) async {
      debugIsDesktop = true;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(() {
        debugIsDesktop = null;
        tester.view.reset();
      });
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      final id = 'nav${_ids++}';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SessionView(conn: conn, sessionId: id),
          ),
        ),
      );
      conn.controller(id).updateInfo(SessionInfo.fromJson({'id': id, 'state': 'idle', 'title': 'session'}));
      await tester.pump();
      await tester.pump();
      final field = find.byType(TextField).last;
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, '/');
      await tester.pump();
      await tester.pump();
      expect(find.text('/cmd0'), findsOneWidget);

      final viewport = tester.getRect(find.ancestor(of: find.text('/cmd0'), matching: find.byType(Scrollable)).first);

      Rect rowRect(int i) {
        final label = find.text('/cmd$i');
        expect(label, findsOneWidget, reason: 'cmd$i is not built');
        RenderObject? r = tester.renderObject(label);
        while (r != null) {
          if (r is RenderBox && r.hasSize && (r.size.height - 34).abs() < 0.01) {
            return r.localToGlobal(Offset.zero) & r.size;
          }
          r = r.parent;
        }
        fail('no 34px row around cmd$i');
      }

      final cut = <String>[];
      void check(int i) {
        final row = rowRect(i);
        if (row.top < viewport.top - 0.01 || row.bottom > viewport.bottom + 0.01) {
          cut.add('cmd$i $row vs viewport $viewport');
        }
      }

      // Walk down past the first screenful.
      for (var i = 1; i <= 20; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        check(i);
      }
      // Wrap from the first to the last command.
      for (var i = 19; i >= 0; i--) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        check(i);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      check(commands.length - 1);

      expect(cut, isEmpty, reason: 'selected rows cut off by the list edge:\n${cut.join('\n')}');

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    });
  }
}

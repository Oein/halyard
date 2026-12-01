// The / list on a landscape phone with the keyboard up: the composer's top is
// near the screen's top, so the list has little room above it. It must stay
// on screen (its top at or below 0) and its first row must be tappable.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

final commands = [
  for (var i = 0; i < 12; i++) {'name': 'cmd$i', 'description': 'Command number $i'},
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
  for (final (size, kb) in [(const Size(844, 390), 200.0), (const Size(852, 393), 200.0)]) {
    for (final embedded in [true, false]) {
      final name = '${size.width.toInt()}x${size.height.toInt()} +kb${kb.toInt()} ${embedded ? 'header' : 'app bar'}';
      testWidgets('/ list stays on screen with little room above the composer ($name)', (tester) async {
        debugIsDesktop = false;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.view.viewInsets = FakeViewPadding(bottom: kb);
        final old = FlutterError.onError;
        FlutterError.onError = (_) {};
        addTearDown(() {
          FlutterError.onError = old;
          debugIsDesktop = null;
          tester.view.reset();
        });
        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final conn = _Conn(key);
        final id = 'room${_ids++}';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: SessionView(conn: conn, sessionId: id, embedded: embedded),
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

        final first = find.text('/cmd0');
        expect(first, findsOneWidget);
        final list = find.ancestor(of: first, matching: find.byType(Material)).first;
        final rect = tester.getRect(list);
        final composerTop = tester.getRect(field).top;
        final row = tester.getRect(first);
        final tappable = first.hitTestable().evaluate().length;
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
        FlutterError.onError = old;
        // ignore: avoid_print
        print('list $rect, first row $row, field top $composerTop');
        expect(
          rect.top,
          greaterThanOrEqualTo(-0.5),
          reason: 'the / list $rect goes past the top of the screen (field top $composerTop)',
        );
        expect(row.top, greaterThanOrEqualTo(0), reason: 'the first command $row is off screen');
        expect(tappable, 1, reason: 'the first command is not tappable');
      });
    }
  }
}

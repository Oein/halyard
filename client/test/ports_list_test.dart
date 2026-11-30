import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/ports_screen.dart';
import 'package:remote_cl/ui/theme.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final calls = <String>[];
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    calls.add(method);
    return const [];
  }
}

void main() {
  testWidgets('the ports list holds only shared ports and ports the user opened', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    conn.sessions['s'] = SessionInfo.fromJson({
      'id': 's',
      'title': 'Web app',
      'state': 'idle',
      'ports': [
        {'port': 5173, 'label': 'Vite'},
      ],
    });
    conn.ports.markOpened(8080);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: PortsScreen(conn: conn),
      ),
    );
    await tester.pump();
    expect(find.text('5173'), findsOneWidget);
    expect(find.text('Vite · Web app'), findsOneWidget);
    expect(find.text('8080'), findsOneWidget);
    expect(conn.calls, isNot(contains('port.list')), reason: 'no list of what listens on the server');
    await tester.tap(find.byTooltip('목록에서 빼기 (포워딩 끄기)'));
    await tester.pump();
    expect(find.text('8080'), findsNothing);
  });
}

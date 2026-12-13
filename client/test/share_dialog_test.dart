import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/share_dialog.dart';
import 'package:remote_cl/ui/theme.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'https://rcl.example.com', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  final calls = <String>[];

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    final p = (params ?? const <String, dynamic>{}) as Map<String, dynamic>;
    calls.add('$method ${p['role'] ?? p['id'] ?? ''}'.trim());
    if (method == 'share.create') {
      return {
        'id': 'share-${p['role']}',
        'kind': p['kind'],
        'targetId': p['targetId'],
        'title': 'Fix the bug',
        'role': p['role'],
        'webUrl': 'https://rcl.example.com/share#token-${p['role']}',
        'appUri': 'rcl://pair?u=https%3A%2F%2Frcl.example.com&c=token-${p['role']}',
        'devices': 1,
        'online': 2,
      };
    }
    return <String, dynamic>{};
  }
}

void main() {
  for (final width in [390.0, 900.0]) {
    testWidgets('sharing a session makes links for each role and ends them ($width wide)', (tester) async {
      tester.view.physicalSize = Size(width, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = _Conn((await tester.runAsync(DhKeyPair.generate))!)
        ..status = LinkStatus.connected
        ..info = ServerInfo.fromJson({'shares': true, 'publicUrl': 'https://rcl.example.com'});
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: ShareDialog(conn: c, targetId: 's1', project: false, title: 'Fix the bug'),
        ),
      );
      expect(find.text('세션 공유 · Fix the bug'), findsOneWidget);
      expect(find.text('보기 전용 링크 만들기'), findsOneWidget);

      await tester.tap(find.text('보기 전용 링크 만들기'));
      await tester.pumpAndSettle();
      expect(c.calls, ['share.create view']);
      expect(find.text('https://rcl.example.com/share#token-view'), findsOneWidget);
      expect(find.textContaining('지금 2명 접속 중'), findsOneWidget);
      expect(c.sharesOf('s1').single.role, ShareRole.view);

      // The other role has a share of its own.
      await tester.tap(find.text('전체 권한'));
      await tester.pumpAndSettle();
      expect(find.text('전체 권한 링크 만들기'), findsOneWidget);
      expect(find.textContaining('믿는 사람에게만'), findsOneWidget);
      await tester.tap(find.text('전체 권한 링크 만들기'));
      await tester.pumpAndSettle();
      expect(find.text('https://rcl.example.com/share#token-full'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('공유 끝내기'), 200);
      await tester.tap(find.text('공유 끝내기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('공유 끝내기').last);
      await tester.pumpAndSettle();
      expect(c.calls.last, 'share.revoke share-full');
      expect(c.sharesOf('s1').single.role, ShareRole.view);
      expect(find.text('전체 권한 링크 만들기'), findsOneWidget);
    });
  }
}

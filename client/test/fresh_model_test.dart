import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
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
  String account = 'main';
  String? model;
  bool oldServer = false;

  Map<String, dynamic> get session => {
    'id': 's',
    'title': 'Scratch',
    'state': 'new',
    'agent': 'claude',
    'permissionMode': 'bypassPermissions',
    'account': ?(account == 'main' ? null : account),
    'model': ?model,
  };

  void publish() {
    final s = SessionInfo.fromJson(session);
    sessions['s'] = s;
    controller('s').updateInfo(s);
    notifyListeners();
  }

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    final p = (params ?? const <String, dynamic>{}) as Map<String, dynamic>;
    switch (method) {
      case 'session.claudeModels':
        calls.add('$method $account');
        if (oldServer) throw Exception('unknown method $method');
        return [
          {'id': 'sonnet', 'name': 'Sonnet 5.5'},
          if (account == 'main') {'id': 'claude-fable-5-1', 'name': 'Fable 5.1'},
        ];
      case 'session.setModel':
        calls.add('$method ${p['model']}');
        model = p['model'] as String;
        publish();
        return session;
      case 'session.setAccount':
        calls.add('$method ${p['account']}');
        account = p['account'] as String;
        return session;
      case 'account.list':
        return {
          'default': 'main',
          'accounts': [
            {'id': 'main', 'email': 'home@example.test', 'state': 'ok'},
            {'id': 'b1', 'label': 'Work', 'email': 'work@example.test', 'state': 'ok'},
          ],
        };
    }
    return method.endsWith('.list') || method == 'session.events' ? const [] : <String, dynamic>{};
  }
}

Future<_Conn> _show(WidgetTester tester, double width) async {
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final c = _Conn((await tester.runAsync(DhKeyPair.generate))!)
    ..status = LinkStatus.connected
    ..info = ServerInfo.fromJson({'accounts': true});
  c.accounts.apply(await c.call('account.list') as Map<String, dynamic>);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: SessionView(conn: c, sessionId: 's', embedded: width > 480)),
    ),
  );
  c.publish();
  await tester.pump(const Duration(milliseconds: 300));
  return c;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  for (final width in [380.0, 700.0, 1100.0]) {
    testWidgets('a session not started yet picks its model ($width wide)', (tester) async {
      final c = await _show(tester, width);
      // The header's pill, however narrow the pane (a phone has no pills),
      // and the button beside the account.
      final header = width > 480;
      expect(find.text('모델 선택'), header ? findsOneWidget : findsNothing);
      expect(find.text('모델: 기본'), findsOneWidget);

      await tester.tap(find.text(header ? '모델 선택' : '모델: 기본'));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('model:claude-fable-5-1')));
      await _settle(tester);
      expect(c.calls, contains('session.setModel claude-fable-5-1'));
      expect(find.text('Fable 5.1'), header ? findsOneWidget : findsNothing);
      expect(find.text('모델: Fable 5.1'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('another account lists its own models, and a missing one is said', (tester) async {
    final c = await _show(tester, 700);
    await tester.tap(find.byKey(const ValueKey('fresh:model')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('model:claude-fable-5-1')));
    await _settle(tester);

    await tester.tap(find.textContaining(' 계정'));
    await _settle(tester);
    await tester.tap(find.text('Work'));
    await _settle(tester);
    expect(c.calls, containsAllInOrder(['session.setAccount b1', 'session.claudeModels b1']));
    expect(find.textContaining('이 계정의 모델 목록에'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('fresh:model')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('model:sonnet')), findsOneWidget);
    expect(find.byKey(const ValueKey('model:claude-fable-5-1')), findsNothing);
    expect(find.text('목록에 없는 모델'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a server without the model list still offers the usual ones', (tester) async {
    final c = await _show(tester, 380);
    c.oldServer = true;
    await tester.tap(find.byKey(const ValueKey('fresh:model')));
    await _settle(tester);
    expect(find.text('모델 목록을 불러오지 못했습니다. 기본 목록을 보여 줍니다.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('model:opus')));
    await _settle(tester);
    expect(c.calls, contains('session.setModel opus'));
    await tester.pumpWidget(const SizedBox());
  });
}

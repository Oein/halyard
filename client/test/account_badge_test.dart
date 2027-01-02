import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/accounts.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/account_badge.dart';
import 'package:remote_cl/ui/accounts.dart';
import 'package:remote_cl/ui/agent_icon.dart';
import 'package:remote_cl/ui/sidebar.dart';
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
  final server = <Map<String, dynamic>>[
    {'id': 'main', 'email': 'home@example.test', 'state': 'ok'},
    {'id': 'b1', 'label': 'Work', 'email': 'work@example.test', 'state': 'ok'},
  ];

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    final p = (params ?? const <String, dynamic>{}) as Map<String, dynamic>;
    switch (method) {
      case 'account.setBadge':
        calls.add('$method ${p['id']} ${p['badge']}');
        server.firstWhere((a) => a['id'] == p['id'])['badge'] = p['badge'];
        return <String, dynamic>{};
      case 'account.list':
        return {'accounts': server, 'default': 'main'};
    }
    return <String, dynamic>{};
  }
}

Future<_Conn> _connected(WidgetTester tester, {bool badges = true}) async {
  final c = _Conn((await tester.runAsync(DhKeyPair.generate))!)
    ..status = LinkStatus.connected
    ..info = ServerInfo.fromJson({'accounts': true, 'accountBadges': badges});
  c.accounts.apply({'accounts': c.server, 'default': 'main'});
  return c;
}

Widget _app(Widget child, {Brightness brightness = Brightness.dark}) =>
    MaterialApp(theme: buildTheme(brightness), home: child);

void main() {
  test('the badge is parsed, and an older server has none', () {
    expect(ClaudeAccount.fromJson({'id': 'a', 'badge': 'icon:work'}).badge, 'icon:work');
    expect(ClaudeAccount.fromJson({'id': 'a'}).badge, '');
    expect(ServerInfo.fromJson({'accounts': true, 'accountBadges': true}).accountBadges, isTrue);
    expect(ServerInfo.fromJson({'accounts': true}).accountBadges, isFalse);
    expect(badgeShape('abc').text, 'ab');
    expect(badgeShape('🏠').text, '🏠');
    expect(badgeShape('icon:home').icon, Icons.home);
    // An icon this app does not know is a plain dot.
    expect(badgeShape('icon:future'), (text: '', icon: null, color: null));
  });

  test('a badge carries the background its user gave it', () {
    final a = ClaudeAccount.fromJson({'id': 'a', 'badge': 'P', 'badgeColor': '#ff8800'});
    expect(badgeShape(a.mark).text, 'P');
    expect(badgeShape(a.mark).color, const Color(0xFFFF8800));
    expect(ClaudeAccount.fromJson({'id': 'a', 'badge': 'P'}).mark, 'P');
    // No badge, nothing to color.
    expect(ClaudeAccount.fromJson({'id': 'a', 'badgeColor': '#ff8800'}).mark, '');
  });

  testWidgets('a session shows the badge of its account only among several', (tester) async {
    final c = await _connected(tester);
    c.server[1]['badge'] = '2';
    c.accounts.apply({'accounts': c.server, 'default': 'main'});
    expect(c.accounts.badgeOf('b1'), '2');
    expect(c.accounts.badgeOf(null), isNull); // the server's own has none chosen
    expect(c.accounts.badgeOf('gone'), isNull);
    final s = SessionInfo.fromJson({'id': 's', 'account': 'b1'});
    expect(c.badgeOf(s), '2');
    expect(c.badgeLabelOf(s), 'Work');
    expect(c.badgeOf(SessionInfo.fromJson({'id': 'k', 'agent': 'codex', 'account': 'b1'})), isNull);

    c.server.removeLast();
    c.accounts.apply({'accounts': c.server, 'default': 'main'});
    expect(c.accounts.badgeOf('b1'), isNull);
    c.server[0]['badge'] = '1';
    c.accounts.apply({'accounts': c.server, 'default': 'main'});
    expect(c.accounts.badgeOf(null), isNull);
  });

  testWidgets('the icon keeps its size and layout with a badge', (tester) async {
    Future<Size> sizeOf(String? badge) async {
      await tester.pumpWidget(
        _app(
          Center(
            child: AgentIcon('claude', size: 13, badge: badge, badgeLabel: 'Work'),
          ),
        ),
      );
      return tester.getSize(find.byType(AgentIcon));
    }

    expect(await sizeOf(null), const Size(13, 13));
    expect(find.byType(AccountBadgeMark), findsNothing);
    expect(find.descendant(of: find.byType(AgentIcon), matching: find.byType(Stack)), findsNothing);
    for (final b in ['', '3', 'AB', '🏠', 'icon:star', 'icon:unknown']) {
      expect(await sizeOf(b), const Size(13, 13), reason: b);
      expect(find.byType(AccountBadgeMark), b.isEmpty ? findsNothing : findsOneWidget, reason: b);
    }
    await sizeOf('7');
    expect(find.text('7'), findsOneWidget);
    expect(find.bySemanticsLabel('Work'), findsOneWidget);
    // It is drawn past the icon's top right corner.
    final icon = tester.getRect(find.byType(AgentIcon)), mark = tester.getRect(find.byType(AccountBadgeMark));
    expect(mark.right, greaterThan(icon.right));
    expect(mark.top, lessThan(icon.top));
  });

  testWidgets('a session row draws it', (tester) async {
    final s = SessionInfo.fromJson({'id': 's', 'state': 'idle', 'title': 'T'});
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 300,
            child: SessionRow(s: s, selected: false, onTap: () {}, badge: '4', badgeLabel: 'Work'),
          ),
        ),
      ),
    );
    expect(find.text('4'), findsOneWidget);
  });

  testWidgets('the chooser sets, changes and clears the badge', (tester) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = await _connected(tester);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SingleChildScrollView(child: AccountsSettings(conn: c)),
        ),
      ),
    );
    await tester.pump();
    Future<void> open() async {
      await tester.tap(find.byTooltip('Work 더보기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('아이콘 표시…'));
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.text('아이콘 표시'), findsOneWidget);
    expect(find.byTooltip('업무'), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, '3'));
    await tester.pump();
    await tester.tap(find.text('적용'));
    await tester.pumpAndSettle();
    expect(c.calls, ['account.setBadge b1 3']);
    expect(c.accounts.byId('b1')!.badge, '3');
    expect(find.text('3'), findsOneWidget); // on the icon in the list

    // Free text, at most two characters.
    await open();
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '3')).selected, isTrue);
    await tester.enterText(find.byType(TextField), 'abc');
    await tester.pump();
    await tester.tap(find.text('적용'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setBadge b1 ab');

    // An icon.
    await open();
    await tester.tap(find.byTooltip('학교'));
    await tester.pump();
    await tester.tap(find.text('적용'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setBadge b1 icon:school');

    // None; and cancelling changes nothing.
    await open();
    await tester.tap(find.widgetWithText(ChoiceChip, '없음'));
    await tester.pump();
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(c.calls.length, 3);
    await open();
    await tester.tap(find.widgetWithText(ChoiceChip, '없음'));
    await tester.pump();
    await tester.tap(find.text('적용'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setBadge b1 ');
    expect(c.accounts.byId('b1')!.badge, '');
  });

  testWidgets('a server without badges is not asked for one', (tester) async {
    final c = await _connected(tester, badges: false);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SingleChildScrollView(child: AccountsSettings(conn: c)),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Work 더보기'));
    await tester.pumpAndSettle();
    expect(find.text('이름 바꾸기'), findsOneWidget);
    expect(find.text('아이콘 표시…'), findsNothing);
  });

  // Draws the badge at the sizes in use, in both themes, to look at.
  testWidgets('the badge at every size in both themes (a picture)', (tester) async {
    tester.view.physicalSize = const Size(1200, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final out = Platform.environment['BADGE_PNG'];
    final key = GlobalKey();
    const badges = ['1', 'AB', '🏠', 'icon:work', 'icon:star', ''];
    Widget themed(Brightness b) {
      final p = b == Brightness.dark ? Palette.dark : Palette.light;
      return Container(
        color: p.bg,
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final size in [11.0, 13.0, 16.0, 18.0])
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final badge in badges)
                      Padding(
                        padding: const EdgeInsets.only(right: 14),
                        child: Theme(
                          data: buildTheme(b),
                          child: AgentIcon('claude', size: size, badge: badge),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      );
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: RepaintBoundary(
          key: key,
          child: Row(mainAxisSize: MainAxisSize.min, children: [themed(Brightness.dark), themed(Brightness.light)]),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(AccountBadgeMark), findsNWidgets(40));
    if (out == null) return;
    await tester.runAsync(() async {
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 6);
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      File(out).writeAsBytesSync(bytes.buffer.asUint8List());
    });
  });
}

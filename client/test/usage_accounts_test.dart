import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/usage_rows.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage.dart';

Map<String, dynamic> _w(int minutes, double used) => {'minutes': minutes, 'usedPercent': used};

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, {this.saved})
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'https://rcl.example.com', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async => saved?.call(),
      );

  final void Function()? saved;
  final calls = <String>[];
  List<Map<String, dynamic>> reply = [];

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'usage.get') calls.add('usage.get ${(params as Map?)?['refresh'] ?? ''}'.trim());
    if (method == 'server.setClaudeUsageAuto') {
      return {'accounts': true, 'claudeUsageAuto': (params! as Map)['enabled']};
    }
    return method == 'usage.get' ? reply : const [];
  }
}

Future<_Conn> _conn(WidgetTester tester, List<Map<String, dynamic>> accounts, {void Function()? saved}) async {
  final c = _Conn((await tester.runAsync(DhKeyPair.generate))!, saved: saved)
    ..status = LinkStatus.connected
    ..info = ServerInfo.fromJson({'accounts': true});
  c.accounts.apply({'accounts': accounts, 'default': 'main'});
  return c;
}

Map<String, dynamic> _acc(String id, {String? label, List<Map<String, dynamic>>? usage, Map<String, dynamic>? more}) =>
    {
      'id': id,
      'email': '$id@example.test',
      'label': ?label,
      'plan': 'max',
      'state': 'ok',
      'usage': usage ?? const [],
      ...?more,
    };

Widget _footer(ServerConn c, {String? agent, String? account, double width = 320}) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomLeft,
      child: SizedBox(
        width: width,
        child: UsageFooter(conn: c, agent: agent, account: account),
      ),
    ),
  ),
);

void main() {
  testWidgets('an account with no figures yet has its row, and why', (tester) async {
    final c = await _conn(tester, [
      _acc('main', usage: [_w(300, 42)]),
      _acc('b1', label: 'Work'),
      _acc('b2', more: {'state': 'signedOut'}),
      _acc('b3', more: {'usageError': 'timeout: boom'}),
      _acc('b4', more: {'authMethod': 'apiKey'}),
    ]);
    await tester.pumpWidget(_footer(c));
    await tester.tap(find.byType(UsageFooter));
    await tester.pumpAndSettle();
    expect(find.textContaining('claude · main@example.test', findRichText: true), findsOneWidget);
    expect(find.textContaining('claude · Work', findRichText: true), findsOneWidget);
    expect(find.text('불러오는 중'), findsWidgets);
    expect(find.text('로그인 필요'), findsWidgets);
    expect(find.text('가져오지 못함'), findsWidgets);
    expect(find.text('API 키 사용 중'), findsWidgets);
    expect(find.byTooltip('timeout: boom'), findsOneWidget, reason: 'the raw error is at hand');
    expect(c.shownUsage().map((u) => u.key), ['claude@main', 'claude@b1', 'claude@b2', 'claude@b3', 'claude@b4']);
    // Opening it asked the server once, without refresh.
    expect(c.calls, ['usage.get']);
  });

  testWidgets('an account turned off is in neither the panel nor the choice of what to show', (tester) async {
    final c = await _conn(tester, [
      _acc('main', usage: [_w(300, 42)], more: {'disabled': true}),
      _acc('b1', usage: [_w(300, 7)], more: {'badge': '1'}),
      _acc('b2', usage: [_w(300, 9)], more: {'badge': '2'}),
    ]);
    expect(c.usageCandidates().map((u) => u.key), ['claude@b1', 'claude@b2']);
    await tester.pumpWidget(_footer(c, agent: 'claude', account: 'b2'));
    expect(find.text('2'), findsOneWidget, reason: "the account's badge on its icon");
    // A session still on the one turned off: not another's figures.
    await tester.pumpWidget(_footer(c, agent: 'claude'));
    expect(find.text('사용량'), findsOneWidget);
    expect(find.textContaining('%', findRichText: true), findsNothing);
    // One left: as with one account, and its choice is its own.
    c.accounts.apply({
      'accounts': [
        _acc('main', usage: [_w(300, 42)], more: {'disabled': true}),
        _acc('b1', usage: [_w(300, 7)]),
      ],
      'default': 'b1',
    });
    final only = c.usageCandidates().single;
    expect((only.key, only.windows.single.usedPercent, c.usageId(only)), ('claude', 7, 'claude@b1'));
  });

  testWidgets('asking for the Claude usage can be turned off, where the server can', (tester) async {
    final c = await _conn(tester, [_acc('main')]);
    Widget settings() => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: SingleChildScrollView(child: UsageSettings(conn: c)),
      ),
    );
    await tester.pumpWidget(settings());
    expect(find.text('Claude 사용량 자동 조회'), findsNothing, reason: 'an older server');

    c.info = ServerInfo.fromJson({'accounts': true, 'claudeUsageAuto': true});
    c.accounts.apply({
      'accounts': [_acc('main')],
      'default': 'main',
    });
    await tester.pump();
    expect(find.textContaining('불러오는 중'), findsOneWidget);
    await tester.tap(find.widgetWithText(SwitchListTile, 'Claude 사용량 자동 조회'));
    await tester.pump();
    expect(c.info!.claudeUsageAuto, isFalse);
    expect(find.textContaining('자동 조회 꺼짐'), findsOneWidget, reason: 'nothing is on its way');
  });

  testWidgets('one account with no figures yet is in the panel, and the footer leads to it', (tester) async {
    final c = await _conn(tester, [_acc('main')]);
    await tester.pumpWidget(_footer(c, agent: 'claude'));
    expect(find.text('불러오는 중'), findsOneWidget);
    await tester.tap(find.text('불러오는 중'));
    await tester.pumpAndSettle();
    expect(find.text('사용량'), findsOneWidget);
    expect(find.text('불러오는 중'), findsNWidgets(2), reason: 'in the line and the row');
    expect(c.usageCandidates().single.key, 'claude');

    // A guest, and a server with no accounts and no figures: nothing.
    c.info = ServerInfo.fromJson({
      'accounts': true,
      'guest': {'grants': <dynamic>[]},
    });
    expect(c.usageCandidates(), isEmpty);
    c.info = ServerInfo.fromJson({});
    c.accounts.clear();
    expect(c.usageCandidates(), isEmpty);
  });

  testWidgets('the usage is asked for with the panel, and every ten minutes while connected', (tester) async {
    final c = await _conn(tester, [_acc('main')]);
    c.startUsagePolling();
    await tester.pump(ServerConn.usagePollEvery);
    expect(c.calls, ['usage.get']);
    await tester.pump(ServerConn.usagePollEvery);
    expect(c.calls, ['usage.get', 'usage.get']);

    // Not while disconnected.
    c.status = LinkStatus.offline;
    await tester.pump(ServerConn.usagePollEvery);
    expect(c.calls, hasLength(2));
    c.status = LinkStatus.connected;
    await tester.pump(ServerConn.usagePollEvery);
    expect(c.calls, hasLength(3));

    // Opening the panel right after an answer does not ask again.
    await tester.pumpWidget(_footer(c, agent: 'claude'));
    await tester.tap(find.byType(UsageFooter));
    await tester.pumpAndSettle();
    expect(c.calls, hasLength(3));

    // Gone with the connection: no timer is left running.
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(ServerConn.usagePollEvery * 2);
    expect(c.calls, hasLength(3));
  });

  testWidgets('a server without usage.get shows no error', (tester) async {
    final failing = _Failing(_Conn((await tester.runAsync(DhKeyPair.generate))!));
    await failing.fetchUsage();
    expect(failing.failed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('many accounts in a narrow, short window scroll and do not overflow', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 420);
    addTearDown(tester.view.reset);
    final c = await _conn(tester, [
      for (var i = 0; i < 8; i++)
        _acc(
          'a$i',
          label: i.isEven ? 'A very long account name number $i of this server' : null,
          usage: i == 3 ? null : [_w(300, 10.0 * i), _w(10080, 90), _w(10080, 12)],
          more: {'email': 'someone.with.a.long.address.$i@example-company.test'},
        ),
    ]);
    c.reply = [
      {
        'agent': 'codex',
        'windows': [_w(10080, 79)],
      },
    ];
    c.usage = [for (final r in c.reply) AgentUsage.fromJson(r)];
    await tester.pumpWidget(_footer(c, width: 320));
    await tester.tap(find.byType(UsageFooter));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('claude · A very long', findRichText: true), findsWidgets);
    // Rows beyond the window are reached by scrolling.
    expect(find.byType(SingleChildScrollView), findsWidgets);
    await tester.drag(find.byType(SingleChildScrollView).first, const Offset(0, -2000));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('codex', findRichText: true), findsOneWidget);
    final screen = Offset.zero & const Size(320, 420);
    for (final m in tester.widgetList<Material>(find.byType(Material)).where((m) => m.elevation == 10)) {
      final r = tester.getRect(find.byWidget(m));
      expect(
        screen.inflate(0.5).contains(r.topLeft) && screen.inflate(0.5).contains(r.bottomRight),
        isTrue,
        reason: '$r',
      );
    }
  });

  testWidgets('on a phone the list keeps its height with an account opened', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.reset);
    final c = await _conn(tester, [
      for (var i = 0; i < 6; i++) _acc('a$i', label: 'n$i', usage: [_w(300, 10), _w(10080, 80)]),
    ]);
    c.usage = [];
    await tester.pumpWidget(_footer(c, width: 360));
    await tester.tap(find.byType(UsageFooter));
    await tester.pumpAndSettle();
    Finder cards() => find.byWidgetPredicate((w) => w is Material && w.elevation == 10);
    final before = tester.getRect(cards());
    await tester.tap(find.textContaining('n0', findRichText: true).last);
    await tester.pumpAndSettle();
    expect(cards(), findsNWidgets(2));
    expect(tester.getRect(cards().last), before);
    expect(tester.takeException(), isNull);
  });

  group('leaving accounts out of the usage view', () {
    testWidgets('hide and show again, kept on the device, a new account is shown', (tester) async {
      var saved = 0;
      final c = await _conn(tester, [
        _acc('main', usage: [_w(300, 42)]),
        _acc('b1', label: 'Work', usage: [_w(300, 7)]),
      ], saved: () => saved++);
      c.usage = [
        AgentUsage.fromJson({
          'agent': 'codex',
          'windows': [_w(10080, 79)],
        }),
      ];
      expect(c.shownUsage().map((u) => u.key), ['claude@main', 'claude@b1', 'codex']);

      await c.setUsageHidden('claude@b1', true);
      expect(saved, 1);
      expect(c.shownUsage().map((u) => u.key), ['claude@main', 'codex']);
      expect(c.usageCandidates(), hasLength(3), reason: 'still to choose from');

      // On this device: the profile is what is saved.
      final back = ServerProfile.fromJson(c.profile.toJson());
      expect(back.hiddenUsage, {'claude@b1'});
      expect(ServerProfile.fromJson({...c.profile.toJson()}..remove('hiddenUsage')).hiddenUsage, isEmpty);

      // A new account is shown by default.
      c.accounts.apply({
        'accounts': [
          _acc('main', usage: [_w(300, 42)]),
          _acc('b1', label: 'Work', usage: [_w(300, 7)]),
          _acc('c2', usage: [_w(300, 3)]),
        ],
        'default': 'main',
      });
      expect(c.shownUsage().map((u) => u.key), ['claude@main', 'claude@c2', 'codex']);

      // Missing for a while (the list is empty when disconnected): kept.
      c.accounts.clear();
      expect(c.shownUsage().map((u) => u.key), ['codex']);
      expect(c.profile.hiddenUsage, {'claude@b1'});
      c.accounts.apply({
        'accounts': [
          _acc('main', usage: [_w(300, 42)]),
          _acc('b1', label: 'Work', usage: [_w(300, 7)]),
        ],
        'default': 'main',
      });
      expect(c.shownUsage().map((u) => u.key), ['claude@main', 'codex']);

      await c.setUsageHidden('claude@b1', false);
      expect(c.shownUsage().map((u) => u.key), ['claude@main', 'claude@b1', 'codex']);
      await c.setUsageHidden('claude@b1', false);
      expect(saved, 2, reason: 'no change, no save');
    });

    testWidgets("the server's own account keeps its choice from one account to several and back", (tester) async {
      final c = await _conn(tester, [
        _acc('main', usage: [_w(300, 42)]),
      ]);
      c.usage = [
        AgentUsage.fromJson({
          'agent': 'claude',
          'windows': [_w(300, 42)],
        }),
      ];
      final single = c.usageCandidates().single;
      expect(single.key, 'claude');
      await c.setUsageHidden(c.usageId(single), true);
      expect(c.shownUsage(), isEmpty);

      c.accounts.apply({
        'accounts': [
          _acc('main', usage: [_w(300, 42)]),
          _acc('b1', usage: [_w(300, 7)]),
        ],
        'default': 'main',
      });
      expect(c.shownUsage().map((u) => u.key), ['claude@b1'], reason: 'main stays out');

      await c.setUsageHidden('claude@b1', true);
      c.accounts.apply({
        'accounts': [
          _acc('main', usage: [_w(300, 42)]),
        ],
        'default': 'main',
      });
      expect(c.shownUsage(), isEmpty);
      await c.setUsageHidden('claude@main', false);
      expect(c.shownUsage().single.key, 'claude');
      expect(c.profile.hiddenUsage, {'claude@b1'});
    });

    testWidgets('the footer of a session whose account is left out shows the way in, not the others', (tester) async {
      final c = await _conn(tester, [
        _acc('main', usage: [_w(300, 42)]),
        _acc('b1', usage: [_w(300, 7)]),
      ]);
      await c.setUsageHidden('claude@b1', true);
      await tester.pumpWidget(_footer(c, agent: 'claude', account: 'b1'));
      expect(find.text('사용량'), findsOneWidget);
      expect(find.text('42%'), findsNothing);
      expect(find.text('7%'), findsNothing);
      // It opens the panel, which has the others.
      await tester.tap(find.text('사용량'));
      await tester.pumpAndSettle();
      expect(find.text('42%'), findsOneWidget);
      expect(find.text('7%'), findsNothing);

      await tester.pumpWidget(_footer(c, agent: 'claude', account: null));
      await tester.pump();
      expect(find.text('42%'), findsNWidgets(2), reason: 'the line, and the panel still open');
    });

    testWidgets('everything left out: no footer; the settings bring them back at once', (tester) async {
      final c = await _conn(tester, [
        _acc('main', usage: [_w(300, 42)]),
        _acc('b1', label: 'Work'),
      ]);
      c.usage = [
        AgentUsage.fromJson({
          'agent': 'codex',
          'windows': [_w(10080, 79)],
        }),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(child: UsageSettings(conn: c)),
                ),
                UsageFooter(conn: c),
              ],
            ),
          ),
        ),
      );
      expect(
        find.byType(SwitchListTile),
        findsNWidgets(3),
        reason: 'both accounts, with or without figures, and Codex',
      );
      expect(find.text('claude · Work'), findsOneWidget);
      expect(find.text('42% · 79%'), findsNothing);
      expect(find.text('42%'), findsOneWidget);
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byType(Switch).at(i));
        await tester.pump();
      }
      expect(c.profile.hiddenUsage, {'claude@main', 'claude@b1', 'codex'});
      expect(c.shownUsage(), isEmpty);
      expect(tester.getSize(find.byType(UsageFooter)).height, 0, reason: 'the footer is gone');
      expect(find.byType(SwitchListTile), findsNWidgets(3), reason: 'the choice stays in the settings');

      await tester.tap(find.byType(Switch).at(1));
      await tester.pump();
      expect(c.shownUsage().map((u) => u.key), ['claude@b1']);
      expect(find.text('불러오는 중'), findsOneWidget, reason: 'in the footer');
      expect(find.textContaining('불러오는 중'), findsNWidgets(2), reason: 'and under its switch');
    });
  });
}

/// A server that has no usage.get.
class _Failing extends _Conn {
  _Failing(_Conn from) : super(from.identity) {
    status = LinkStatus.connected;
  }
  bool failed = false;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    failed = true;
    throw RpcException('unknown_method', 'unknown method');
  }
}

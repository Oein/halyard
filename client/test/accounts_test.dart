import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/accounts.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/accounts.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage.dart';
import 'package:remote_cl/ui/widgets.dart';

Map<String, dynamic> _window(int minutes, double used) => {'minutes': minutes, 'usedPercent': used};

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
    {
      'id': 'main',
      'email': 'home@example.test',
      'plan': 'max',
      'state': 'ok',
      'usage': [_window(300, 42)],
    },
    {
      'id': 'b1',
      'label': 'Work',
      'email': 'work@example.test',
      'plan': 'pro',
      'state': 'ok',
      'usage': [_window(300, 7)],
    },
  ];
  String def = 'main';
  Map<String, dynamic>? pending;

  Map<String, dynamic> get answer => {'accounts': server, 'default': def, 'login': ?pending};

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    final p = (params ?? const <String, dynamic>{}) as Map<String, dynamic>;
    if (method.startsWith('account.') && method != 'account.list' || method == 'session.setAccount') {
      calls.add('$method ${p.values.join(' ')}'.trim());
    }
    switch (method) {
      case 'account.login':
        return pending = {
          'id': 'l1',
          'url': 'https://claude.ai/oauth/authorize?x=1',
          'account': ?p['account'],
          'expires': DateTime.now().add(const Duration(minutes: 10)).toUtc().toIso8601String(),
        };
      case 'account.loginCode':
        pending = null;
        if (p['code'] == 'bad') throw Exception('로그인하지 못했습니다: not accepted');
        final added = {'id': 'c2', 'label': 'Third', 'email': 'third@example.test', 'state': 'ok'};
        server.add(added);
        return added;
      case 'account.setDefault':
        def = p['id'] as String;
        return answer;
      case 'account.setDisabled':
        for (final a in server) {
          if (a['id'] == p['id']) a['disabled'] = p['disabled'];
        }
        if (p['disabled'] == true && def == p['id']) def = server.firstWhere((a) => a['disabled'] != true)['id'] as String;
        return answer;
      case 'account.remove':
        server.removeWhere((a) => a['id'] == p['id']);
        return {'revoked': true};
      case 'session.setAccount':
        return {'id': p['id'], 'state': 'starting', if (p['account'] != 'main') 'account': p['account']};
      case 'account.list':
        return answer;
    }
    return method.endsWith('.list') || method == 'session.events' ? const [] : <String, dynamic>{};
  }
}

Future<_Conn> _connected(WidgetTester tester) async {
  final c = _Conn((await tester.runAsync(DhKeyPair.generate))!)
    ..status = LinkStatus.connected
    ..info = ServerInfo.fromJson({'accounts': true, 'accountsDisable': true});
  c.accounts.apply(c.answer);
  return c;
}

Widget _app(Widget child) => MaterialApp(theme: buildTheme(Brightness.dark), home: child);

void main() {
  for (final width in [360.0, 900.0]) {
    testWidgets('the accounts in the settings: told apart, chosen, removed ($width wide)', (tester) async {
      tester.view.physicalSize = Size(width, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = await _connected(tester);
      c.sessions['s1'] = SessionInfo.fromJson({'id': 's1', 'state': 'idle', 'account': 'b1'});
      c.sessions['s2'] = SessionInfo.fromJson({'id': 's2', 'state': 'exited'});
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: SingleChildScrollView(child: AccountsSettings(conn: c)),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('home@example.test'), findsOneWidget);
      expect(find.text('Work'), findsOneWidget);
      expect(find.text('work@example.test · Pro'), findsOneWidget);
      expect(find.text('세션 1개 (1개 실행 중) · 5시간 7%'), findsOneWidget);
      expect(find.text('세션 1개 · 5시간 42%'), findsOneWidget);

      await tester.tap(find.text('Work'));
      await tester.pumpAndSettle();
      expect(c.calls, ['account.setDefault b1']);
      expect(c.accounts.defaultId, 'b1');

      // The machine's own cannot be removed.
      await tester.tap(find.byTooltip('home@example.test 더보기'));
      await tester.pumpAndSettle();
      expect(find.text('다시 로그인'), findsOneWidget);
      expect(find.text('제거'), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Work 더보기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('제거'));
      await tester.pumpAndSettle();
      expect(find.text('Work 계정을 제거할까요?'), findsOneWidget);
      expect(find.textContaining('세션 1개와 대화는 그대로 남고'), findsOneWidget);
      await tester.tap(find.text('취소'));
      await tester.pumpAndSettle();
      expect(c.calls.length, 1);
      await tester.tap(find.byTooltip('Work 더보기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('제거'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('제거').last);
      await tester.pumpAndSettle();
      expect(c.calls.last, 'account.remove b1');
      expect(find.text('Work'), findsNothing);
    });
  }

  testWidgets('an account is added with the code of the login page', (tester) async {
    final c = await _connected(tester);
    final opened = <Uri>[];
    await tester.pumpWidget(_app(AccountLoginPanel(conn: c, open: (u) async => opened.add(u))));
    await tester.enterText(find.byType(TextField), 'Third');
    await tester.tap(find.text('로그인 페이지 열기'));
    await tester.pumpAndSettle();
    expect(c.calls, ['account.login Third']);
    expect(opened.single.host, 'claude.ai');

    // A wrong code ends that login: another page is needed.
    await tester.enterText(find.byType(TextField), 'bad');
    await tester.pump();
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(find.textContaining('not accepted'), findsOneWidget);
    expect(find.text('로그인 페이지 열기'), findsOneWidget);

    await tester.tap(find.text('로그인 페이지 열기'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), ' good#state ');
    await tester.pump();
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.loginCode l1 good#state');
    expect(find.text('Third 계정을 추가했습니다'), findsOneWidget);
    await tester.tap(find.text('새 세션에 사용'));
    await tester.pumpAndSettle();
    expect(c.accounts.defaultId, 'c2');
  });

  testWidgets('a running session moves only once starting it again is agreed to', (tester) async {
    final c = await _connected(tester);
    final running = SessionInfo.fromJson({'id': 's1', 'state': 'idle'});
    c.sessions['s1'] = running;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) =>
              TextButton(onPressed: () => pickSessionAccount(context, c, running), child: const Text('pick')),
        ),
      ),
    );
    Future<void> pick() async {
      await tester.tap(find.text('pick'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Work'));
      await tester.pumpAndSettle();
    }

    await pick();
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(c.calls, isEmpty);
    await pick();
    await tester.tap(find.text('다시 시작'));
    await tester.pumpAndSettle();
    expect(c.calls, ['session.setAccount s1 b1 true']);
    expect(c.sessions['s1']!.account, 'b1');

    // Stopped, it just takes the account.
    c.sessions['s1'] = SessionInfo.fromJson({'id': 's1', 'state': 'exited'});
    await pick();
    expect(c.calls.last, 'session.setAccount s1 b1');
  });

  for (final desktop in [true, false]) {
    testWidgets('the fresh session controls are one height (${desktop ? 'desktop' : 'touch'})', (tester) async {
      debugIsDesktop = desktop;
      addTearDown(() => debugIsDesktop = null);
      final c = await _connected(tester);
      c.projects = [
        Project.fromJson({'id': 'p', 'name': 'app', 'path': '/app', 'git': true}),
      ];
      c.sessions['s'] = SessionInfo.fromJson({'id': 's', 'projectId': 'p', 'agent': 'claude', 'state': 'new'});
      await tester.pumpWidget(_app(Scaffold(body: SessionView(conn: c, sessionId: 's', embedded: true))));
      await tester.pump(const Duration(milliseconds: 300));

      // What is drawn: a touch button's tap target is taller than its box.
      double drawn(Finder button) => tester.getSize(find.descendant(of: button, matching: find.byType(Material))).height;
      expect(drawn(find.byType(AccountChoice)), controlHeight);
      expect(drawn(find.byKey(const ValueKey('fresh:model'))), controlHeight);
      expect(tester.getSize(find.byKey(const ValueKey('fresh:worktree'))).height, controlHeight);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    });
  }

  for (final width in [380.0, 1100.0]) {
    testWidgets('a session shows its account and offers the others ($width wide)', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = await _connected(tester);
      c.projects = [
        Project.fromJson({'id': 'p', 'name': 'app', 'path': '/app', 'git': true}),
      ];
      Future<void> show(Map<String, dynamic> session) async {
        c.sessions['s'] = SessionInfo.fromJson({
          'id': 's',
          'projectId': 'p',
          'title': 'T',
          'agent': 'claude',
          ...session,
        });
        await tester.pumpWidget(
          _app(
            Scaffold(
              body: SessionView(key: ValueKey(session.toString()), conn: c, sessionId: 's', embedded: width > 480),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
      }

      // Not started yet: beside the worktree switch.
      await show({'state': 'new', 'account': 'b1'});
      expect(find.text('Work 계정'), findsOneWidget);
      expect(find.text('워크트리에서 작업'), findsOneWidget);

      await show({'state': 'idle', 'account': 'b1'});
      expect(find.text('Work'), width > 480 ? findsOneWidget : findsNothing);
      await tester.tap(find.byTooltip('더보기').last);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Claude 계정…'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('이 세션의 Claude 계정'), findsOneWidget);
      await tester.tapAt(const Offset(3, 3));
      await tester.pump(const Duration(milliseconds: 500));

      // Nothing to choose: nothing to see.
      c.server.removeLast();
      c.accounts.apply(c.answer);
      await show({'state': 'new'});
      expect(find.byType(AccountChoice), findsNothing);
      expect(find.text('워크트리에서 작업'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    });
  }

  testWidgets("the usage is the session's account's", (tester) async {
    final c = await _connected(tester);
    c.usage = [
      AgentUsage.fromJson({
        'agent': 'claude',
        'windows': [_window(300, 42)],
      }),
      AgentUsage.fromJson({
        'agent': 'codex',
        'windows': [_window(300, 3)],
      }),
    ];
    Future<void> show(String? account) => tester.pumpWidget(
      _app(
        Scaffold(
          body: SizedBox(
            width: 260,
            child: UsageFooter(conn: c, agent: 'claude', account: account),
          ),
        ),
      ),
    );
    await show(null);
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('7%'), findsNothing);
    await show('b1');
    expect(find.text('7%'), findsOneWidget);
    expect(find.text('42%'), findsNothing);
    expect(c.accounts.split(c.usage).map((u) => u.key), ['claude@main', 'claude@b1', 'codex']);

    // With one account, its row is Claude's, where it was.
    c.server.removeLast();
    c.accounts.apply(c.answer);
    expect(c.accounts.split(c.usage).map((u) => u.key), ['claude', 'codex']);
  });

  testWidgets('an account turned off leaves the list, sits in a collapsed section and comes back', (tester) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = await _connected(tester);
    c.sessions['s1'] = SessionInfo.fromJson({'id': 's1', 'state': 'idle', 'account': 'b1'});
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SingleChildScrollView(child: AccountsSettings(conn: c)),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('사용 안 함 '), findsNothing);

    // A running session on it: what happens is said first.
    await tester.tap(find.byTooltip('Work 더보기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('사용 안 함'));
    await tester.pumpAndSettle();
    expect(find.text('Work 계정을 사용 안 함으로 바꿀까요?'), findsOneWidget);
    expect(find.textContaining('실행 중인 세션 1개는 끝날 때까지 그대로'), findsOneWidget);
    await tester.tap(find.text('사용 안 함').last);
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setDisabled b1 true');
    expect(c.accounts.enabled.map((a) => a.id), ['main']);
    expect(c.accounts.several, isFalse);
    // Dimmed in a collapsed section, with a name still for its session.
    expect(find.text('사용 안 함 1개'), findsOneWidget);
    expect(find.text('Work'), findsNothing);
    expect(c.accounts.nameOf('b1'), 'Work');
    expect(c.accounts.nameOf(null), isNull);
    await tester.tap(find.text('사용 안 함 1개'));
    await tester.pumpAndSettle();
    expect(find.text('Work'), findsOneWidget);
    await tester.tap(find.text('다시 사용'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setDisabled b1 false');
    expect(c.accounts.several, isTrue);
    expect(find.textContaining('사용 안 함 '), findsNothing);

    // The default one: which takes its place is said. The last one stays.
    await tester.tap(find.byTooltip('home@example.test 더보기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('사용 안 함'));
    await tester.pumpAndSettle();
    expect(find.textContaining('기본 계정은 Work 계정으로 바뀝니다'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(c.calls.last, 'account.setDisabled b1 false');
  });

  testWidgets('a session on an account turned off is still named, and the picker leaves it out', (tester) async {
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = await _connected(tester);
    c.server[1]['disabled'] = true;
    c.accounts.apply(c.answer);
    expect(c.accounts.several, isFalse);
    expect(c.accounts.showsAccount('b1'), isTrue);
    expect(c.accounts.showsAccount(null), isFalse);
    c.sessions['s'] = SessionInfo.fromJson({'id': 's', 'state': 'idle', 'agent': 'claude', 'account': 'b1'});
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SessionView(conn: c, sessionId: 's', embedded: true),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Work'), findsOneWidget);
    await tester.tap(find.byTooltip('더보기').last);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Claude 계정…'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('이 세션의 Claude 계정'), findsOneWidget);
    expect(find.text('home@example.test'), findsOneWidget);
    expect(find.textContaining('work@example.test'), findsNothing);
    await tester.tapAt(const Offset(3, 3));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('without the capability the choice is not offered', (tester) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = await _connected(tester);
    c.info = ServerInfo.fromJson({'accounts': true});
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
    expect(find.text('다시 로그인'), findsOneWidget);
    expect(find.text('사용 안 함'), findsNothing);
  });

  testWidgets('an older server and a guest have no accounts', (tester) async {
    final c = await _connected(tester);
    expect(c.hasAccounts, isTrue);
    c.info = ServerInfo.fromJson({'shares': true});
    expect(c.hasAccounts, isFalse);
    c.info = ServerInfo.fromJson({
      'accounts': true,
      'guest': {'grants': <dynamic>[]},
    });
    expect(c.hasAccounts, isFalse);
    expect(SessionInfo.fromJson({'id': 's'}).account, isNull);
    expect(ClaudeAccount.fromJson({'id': 'z', 'state': 'later'}).state, AccountState.unknown);
  });
}

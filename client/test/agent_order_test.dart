import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/order.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/usage_rows.dart';
import 'package:remote_cl/ui/accounts.dart';
import 'package:remote_cl/ui/agent_settings.dart';
import 'package:remote_cl/ui/reorder_list.dart';
import 'package:remote_cl/ui/theme.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, this.saves)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'https://rcl.example.com', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async => saves.add(1),
      );

  /// One entry per save of the profile.
  final List<int> saves;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      const <dynamic>[];
}

CodingAgent _agent(String id, {bool installed = true, String? name}) =>
    CodingAgent(id: id, name: name ?? id, installed: installed);

Map<String, dynamic> _acc(String id, {String? label, String state = 'ok', bool disabled = false}) => {
  'id': id,
  'email': '$id@example.test',
  'label': ?label,
  'plan': 'max',
  'state': state,
  'disabled': disabled,
  'usage': [
    {'minutes': 300, 'usedPercent': 10},
  ],
};

Future<_Conn> _conn(WidgetTester tester, {List<CodingAgent>? agents, List<Map<String, dynamic>>? accounts}) async {
  final c = _Conn((await tester.runAsync(DhKeyPair.generate))!, [])
    ..status = LinkStatus.connected
    ..info = ServerInfo.fromJson({'accounts': true})
    ..agents = agents ?? [_agent('claude'), _agent('codex'), _agent('amp'), _agent('pi', installed: false)];
  if (accounts != null) c.accounts.apply({'accounts': accounts, 'default': 'main'});
  return c;
}

List<String> _ids(Iterable<CodingAgent> agents) => [for (final a in agents) a.id];

AgentUsage _usage(String agent) => AgentUsage.fromJson({
  'agent': agent,
  'windows': [
    {'minutes': 300, 'usedPercent': 5},
  ],
});

Widget _page(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(body: ListView(padding: const EdgeInsets.symmetric(horizontal: 16), children: [child])),
);

void _size(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

Finder _handle(String name) => find.byWidgetPredicate((w) => w is DragHandle && w.name == name);

/// Drags the row of [name] onto the place of [onto].
Future<void> _drag(WidgetTester tester, String name, String onto) async {
  final from = tester.getCenter(_handle(name)), to = tester.getCenter(_handle(onto));
  final gesture = await tester.startGesture(from);
  await tester.pump(const Duration(milliseconds: 100));
  // A little further than the row itself, past its middle.
  final step = (to.dy - from.dy) + (to.dy > from.dy ? 10 : -10);
  for (var i = 1; i <= 10; i++) {
    await gesture.moveTo(from + Offset(0, step * i / 10));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

Switch _switch(WidgetTester tester, String name) =>
    tester.widget<Switch>(find.descendant(of: find.widgetWithText(ListTile, name), matching: find.byType(Switch)));

void main() {
  test('named ones first, the rest as they were', () {
    expect(orderedBy(['claude', 'codex', 'amp', 'pi'], ['amp', 'gone', 'codex'], (x) => x), [
      'amp',
      'codex',
      'claude',
      'pi',
    ]);
    expect(orderedBy(['b', 'a'], const [], (x) => x), ['b', 'a']);
  });

  test('a new order leaves what is not listed in its place', () {
    expect(reordered(const [], ['b', 'a']), ['b', 'a']);
    expect(reordered(['a', 'off', 'b'], ['b', 'a']), ['b', 'off', 'a']);
    expect(reordered(['a', 'off'], ['new', 'a']), ['new', 'off', 'a']);
  });

  testWidgets('installed agents follow the device order and leave out the hidden', (tester) async {
    final c = await _conn(tester);
    expect(_ids(c.installedAgents), ['claude', 'codex', 'amp']);
    await c.setAgentOrder(['amp', 'pi', 'codex']);
    expect(_ids(c.installedAgents), ['amp', 'codex', 'claude']);
    await c.setAgentHidden('codex', true);
    await c.setAgentHidden('codex', true);
    expect(c.saves, hasLength(2), reason: 'no change, no save');
    expect(_ids(c.installedAgents), ['amp', 'claude']);
    expect(_ids(c.orderedAgents), ['amp', 'codex', 'claude']);
    // Every installed one hidden: all of them, rather than nothing to start.
    await c.setAgentHidden('amp', true);
    await c.setAgentHidden('claude', true);
    expect(_ids(c.installedAgents), ['amp', 'codex', 'claude']);
  });

  testWidgets('usage rows follow the agent and account order, without the hidden agents', (tester) async {
    final c = await _conn(tester, accounts: [_acc('main'), _acc('b1'), _acc('b2')]);
    c.usage = [_usage('codex'), _usage('amp')];
    List<String> keys() => [for (final u in c.usageCandidates()) u.key];
    expect(keys(), ['claude@main', 'claude@b1', 'claude@b2', 'codex', 'amp']);
    await c.setAgentOrder(['amp', 'claude', 'codex']);
    await c.setAccountOrder(['b2', 'main', 'b1']);
    expect(keys(), ['amp', 'claude@b2', 'claude@main', 'claude@b1', 'codex']);
    await c.setAgentHidden('claude', true);
    expect(keys(), ['amp', 'codex']);
    await c.setAgentHidden('claude', false);
    await c.setAgentHidden('codex', true);
    expect(keys(), ['amp', 'claude@b2', 'claude@main', 'claude@b1']);
  });

  testWidgets('an account turned off keeps its place in the order', (tester) async {
    final c = await _conn(tester, accounts: [_acc('main'), _acc('b1'), _acc('b2')]);
    await c.setAccountOrder(['b2', 'b1', 'main']);
    c.accounts.apply({
      'accounts': [_acc('main'), _acc('b1', disabled: true), _acc('b2')],
      'default': 'main',
    });
    await c.setAccountOrder(['main', 'b2']);
    c.accounts.apply({
      'accounts': [_acc('main'), _acc('b1'), _acc('b2')],
      'default': 'main',
    });
    expect([for (final a in c.accounts.enabled) a.id], ['main', 'b1', 'b2']);
  });

  test('the order and the hidden agents are kept with the server profile', () {
    final p = ServerProfile(
      serverId: 'x',
      name: 't',
      url: 'u',
      serverKey: Uint8List(32),
      agentOrder: ['amp', 'claude'],
      hiddenAgents: {'codex', 'amp'},
      accountOrder: ['b1', 'main'],
    );
    final back = ServerProfile.fromJson(p.toJson());
    expect(back.agentOrder, ['amp', 'claude']);
    expect(back.hiddenAgents, {'codex', 'amp'});
    expect(back.accountOrder, ['b1', 'main']);
    // A profile saved before there were any.
    final old = ServerProfile.fromJson(
      p.toJson()
        ..remove('agentOrder')
        ..remove('hiddenAgents')
        ..remove('accountOrder'),
    );
    expect(old.agentOrder, isEmpty);
    expect(old.hiddenAgents, isEmpty);
    expect(old.accountOrder, isEmpty);
  });

  for (final width in [800.0, 360.0]) {
    testWidgets('agent settings at $width: drag to order, the last one stays on', (tester) async {
      _size(tester, Size(width, 780));
      final c = await _conn(
        tester,
        agents: [
          _agent('claude', name: 'Claude Code'),
          _agent('codex', name: 'An agent with a very long name that does not fit a phone'),
          _agent('amp', name: 'Amp'),
          _agent('pi', installed: false, name: 'Pi'),
        ],
      );
      await tester.pumpWidget(_page(AgentSettings(conn: c)));
      const long = 'An agent with a very long name that does not fit a phone';
      await _drag(tester, 'Amp', 'Claude Code');
      expect(c.profile.agentOrder, ['amp', 'claude', 'codex']);
      expect(c.saves, hasLength(1));
      expect(tester.getTopLeft(find.text('Amp')).dy, lessThan(tester.getTopLeft(find.text('Claude Code')).dy));
      await _drag(tester, 'Amp', long);
      expect(c.profile.agentOrder, ['claude', 'codex', 'amp']);

      await tester.tap(find.descendant(of: find.widgetWithText(ListTile, 'Claude Code'), matching: find.byType(Switch)));
      await tester.pump();
      await tester.tap(find.descendant(of: find.widgetWithText(ListTile, long), matching: find.byType(Switch)));
      await tester.pump();
      expect(c.profile.hiddenAgents, {'claude', 'codex'});
      expect(_switch(tester, 'Amp').onChanged, isNull, reason: 'the last one offered');
      expect(_switch(tester, 'Claude Code').onChanged, isNotNull);

      await tester.tap(find.text('설치 안 됨 1개'));
      await tester.pumpAndSettle();
      expect(find.text('Pi'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('account settings at $width: drag to order', (tester) async {
      _size(tester, Size(width, 780));
      const long = 'A very long account name of this server';
      final c = await _conn(
        tester,
        accounts: [_acc('main', label: 'Home'), _acc('b1', label: long, state: 'signedOut'), _acc('b2', label: 'Work')],
      );
      await tester.pumpWidget(_page(AccountsSettings(conn: c)));
      await tester.pumpAndSettle();
      await _drag(tester, 'Work', 'Home');
      expect(c.profile.accountOrder, ['b2', 'main', 'b1']);
      expect([for (final a in c.accounts.enabled) a.id], ['b2', 'main', 'b1']);
      expect(c.saves, hasLength(1));
      expect(tester.getTopLeft(find.text('Work')).dy, lessThan(tester.getTopLeft(find.text('Home')).dy));
      // The name of a signed out one, with its login button, keeps some room.
      expect(tester.getSize(find.text(long)).width, greaterThan(40));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('one agent or one account has no drag handle', (tester) async {
    final c = await _conn(tester, agents: [_agent('claude')], accounts: [_acc('main')]);
    await tester.pumpWidget(_page(Column(children: [AgentSettings(conn: c), AccountsSettings(conn: c)])));
    await tester.pumpAndSettle();
    expect(find.byType(DragHandle), findsNothing);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
  });
}

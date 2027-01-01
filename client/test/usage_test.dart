import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage.dart';

void main() {
  test('usage labels', () {
    expect(windowLabel(300), '5시간');
    expect(windowLabel(10080), '주간');
    final now = DateTime(2026, 11, 29, 12);
    expect(untilLabel(now.add(const Duration(hours: 3, minutes: 54)), now: now), '3시간 54분');
    expect(untilLabel(now.add(const Duration(days: 6, hours: 7)), now: now), '6일 7시간');
    expect(untilLabel(now.subtract(const Duration(minutes: 1)), now: now), '곧');
  });

  test('how far a window has run', () {
    final now = DateTime(2026, 11, 29, 12);
    UsageWindow w(int minutes, Duration? left) =>
        UsageWindow(minutes: minutes, usedPercent: 0, resetsAt: left == null ? null : now.add(left));
    expect(windowElapsed(w(300, const Duration(hours: 2)), now: now), closeTo(0.6, 1e-9));
    expect(windowElapsed(w(300, const Duration(hours: 6)), now: now), 0);
    expect(windowElapsed(w(300, const Duration(minutes: -1)), now: now), isNull);
    expect(windowElapsed(w(300, null), now: now), isNull);
    expect(windowElapsed(w(0, const Duration(hours: 1)), now: now), isNull);
  });

  testWidgets("the sidebar's usage: a line, the whole of it on hover, an agent in full on its row", (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = ServerConn(
      profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
      identity: key,
      deviceName: 't',
      onProfileChanged: () async {},
    );
    conn.usage = [
      AgentUsage.fromJson({
        'agent': 'claude',
        'plan': 'max',
        'windows': [
          {
            'minutes': 300,
            'usedPercent': 42.4,
            'resetsAt': DateTime.now()
                .add(const Duration(hours: 2, minutes: 53, seconds: 30))
                .toUtc()
                .toIso8601String(),
          },
          {'minutes': 10080, 'usedPercent': 93},
        ],
      }),
      AgentUsage.fromJson({'agent': 'codex', 'error': 'not signed in'}),
    ];
    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: SizedBox(width: 260, child: UsageFooter(conn: conn)),
          ),
        ),
      ),
    );
    // The line: percents only.
    expect(find.text('● 42% · ● 93%', findRichText: true), findsOneWidget);
    expect(find.text('사용량'), findsNothing);
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: tester.getCenter(find.text('● 42% · ● 93%', findRichText: true)));
    await tester.pump();
    expect(find.text('사용량'), findsOneWidget);
    expect(find.textContaining('2시간 53분 후 초기화'), findsOneWidget);
    // Its row, hovered: the agent in full beside.
    await g.moveTo(tester.getCenter(find.text('5시간')));
    await tester.pump();
    expect(find.text('방금 업데이트됨'), findsNothing, reason: 'no update time given');
    expect(find.text('93%'), findsNWidgets(2), reason: 'in its row and in the detail');
    // Only the 5-hour limit says when it resets, and only its full bar is marked.
    expect(find.byKey(const ValueKey('usage-elapsed')), findsOneWidget);
    await g.removePointer();
  });

  test('a limit says what it limits when the agent has several of a length', () {
    final w = AgentUsage.fromJson({
      'agent': 'antigravity',
      'windows': [
        {'minutes': 10080, 'usedPercent': 1.3, 'label': 'Gemini'},
        {'minutes': 300, 'usedPercent': 0, 'label': 'Claude·GPT'},
      ],
    }).windows;
    expect(limitLabel(w[0]), 'Gemini 주간');
    expect(limitLabel(w[1]), 'Claude·GPT 5시간');
    expect(limitLabel(UsageWindow(minutes: 300, usedPercent: 1)), '5시간');
  });

  testWidgets("the line shows the usage of the session in view's agent", (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = ServerConn(
      profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
      identity: key,
      deviceName: 't',
      onProfileChanged: () async {},
    );
    conn.usage = [
      AgentUsage.fromJson({
        'agent': 'claude',
        'windows': [
          {'minutes': 300, 'usedPercent': 26},
          {'minutes': 10080, 'usedPercent': 72},
        ],
      }),
      AgentUsage.fromJson({
        'agent': 'codex',
        'windows': [
          {'minutes': 10080, 'usedPercent': 79},
        ],
      }),
    ];
    Widget app(String? agent) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: 260,
            child: UsageFooter(conn: conn, agent: agent),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app('codex'));
    expect(find.text('79%'), findsOneWidget);
    expect(find.text('● 26% · ● 72%', findRichText: true), findsNothing);
    await tester.pumpWidget(app('claude'));
    expect(find.text('● 26% · ● 72%', findRichText: true), findsOneWidget);
    expect(find.text('79%'), findsNothing);
    // An agent without usage, or no session: all of them.
    await tester.pumpWidget(app('antigravity'));
    expect(find.text('● 26% · ● 72%', findRichText: true), findsOneWidget);
    expect(find.text('79%'), findsOneWidget);
    await tester.pumpWidget(app(null));
    expect(find.text('79%'), findsOneWidget);
  });

  testWidgets('on a phone the usage stays on the screen, the agent in full above the list', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = ServerConn(
      profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
      identity: key,
      deviceName: 't',
      onProfileChanged: () async {},
    );
    conn.usage = [
      AgentUsage.fromJson({
        'agent': 'claude',
        'windows': [
          {'minutes': 300, 'usedPercent': 26},
          {'minutes': 10080, 'usedPercent': 72},
        ],
      }),
      AgentUsage.fromJson({
        'agent': 'codex',
        'windows': [
          {'minutes': 10080, 'usedPercent': 79},
        ],
      }),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: UsageFooter(conn: conn),
          ),
        ),
      ),
    );
    await tester.tap(find.text('● 26% · ● 72%', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.text('사용량'), findsOneWidget);
    await tester.tap(find.text('5시간'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'no overflow');
    final screen = Offset.zero & const Size(390, 844);
    final cards = [
      for (final m in tester.widgetList<Material>(find.byType(Material)).where((m) => m.elevation == 10))
        tester.getRect(find.byWidget(m)),
    ];
    expect(cards, hasLength(2), reason: 'the list and the agent in full');
    for (final r in cards) {
      expect(
        screen.contains(r.topLeft) && screen.contains(r.bottomRight - const Offset(0.1, 0.1)),
        isTrue,
        reason: '$r',
      );
    }
    // The agent in full sits above the list.
    final list = cards.firstWhere((r) => r.contains(tester.getCenter(find.text('사용량'))));
    final full = cards.firstWhere((r) => r != list);
    expect(full.bottom, lessThanOrEqualTo(list.top));
  });
}

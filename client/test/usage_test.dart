import 'dart:typed_data';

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

  testWidgets("the sidebar's usage shows each agent's limits", (tester) async {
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
          {'minutes': 300, 'usedPercent': 42.4, 'resetsAt': '2026-11-29T15:00:00Z'},
          {'minutes': 10080, 'usedPercent': 93},
        ],
      }),
      AgentUsage.fromJson({'agent': 'codex', 'error': 'not signed in'}),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: UsageFooter(conn: conn)),
      ),
    );
    expect(find.text('5시간 42%'), findsOneWidget);
    expect(find.text('주간 93%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2), reason: 'none for Codex, not signed in');
  });
}

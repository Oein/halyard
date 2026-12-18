import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage_chart.dart';

class Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

UsagePoint pt(DateTime base, int min, double p) => UsagePoint(base.add(Duration(minutes: min)), p);

List<UsageSeries> sample() {
  final now = DateTime.now();
  final t0 = now.subtract(const Duration(hours: 10));
  return [
    UsageSeries(minutes: 300, points: [for (var i = 0; i <= 20; i++) pt(t0, i * 25, (i * 4).toDouble())]),
    UsageSeries(minutes: 10080, points: [for (var i = 0; i <= 20; i++) pt(t0, i * 25, 30 + i * 0.5)]),
  ];
}

Future<AppState> appState(WidgetTester tester, [Mem? mem]) async {
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  return (await tester.runAsync(() => AppState.forTest(AppStorage(mem ?? Mem()), key)))!;
}

Widget host(AppState app, Widget child, {double width = 300}) => AppScope(
  state: app,
  child: MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: SizedBox(width: width, child: child),
      ),
    ),
  ),
);

AgentUsage usage([DateTime? at]) => AgentUsage(agent: 'claude', updatedAt: at ?? DateTime(2026, 12, 1));

void main() {
  test('history is read from the server', () {
    final s = parseUsageHistory({
      'windows': [
        {
          'minutes': 300,
          'points': [
            {'t': 1800000000, 'p': 12.5, 'r': 1800018000},
            {'t': 1800000600, 'p': 20},
          ],
        },
      ],
    });
    expect(s.single.minutes, 300);
    expect(s.single.points[0].p, 12.5);
    expect(s.single.points[0].resetsAt!.difference(s.single.points[0].t).inHours, 5);
    expect(s.single.points[1].resetsAt, isNull);
    expect(parseUsageHistory(null), isEmpty);
    expect(ServerInfo.fromJson({'usageHistory': true, 'version': '', 'protocolVersion': 1}).usageHistory, isTrue);
  });

  test('a reset is a drop and a long silence a gap', () {
    final t = DateTime(2026, 12, 1);
    final segs = chartSegments([
      pt(t, 0, 10),
      pt(t, 30, 40),
      pt(t, 60, 5), // reset
      pt(t, 90, 8),
      pt(t, 400, 9), // 5 hours later
      pt(t, 430, 9),
    ]);
    expect(segs.length, 2);
    // The reset: up to the old value at its own time, then straight down.
    expect([for (final p in segs[0]) p.p], [10, 40, 40, 5, 8]);
    expect(segs[0][2].t, segs[0][3].t);
    expect(segs[1].length, 2);
    // A drop after a long silence is a gap, not a line.
    expect(chartSegments([pt(t, 0, 80), pt(t, 300, 2)]).length, 2);
    expect(chartSegments([]), isEmpty);
  });

  test('the value at a time is the last one, unless it is old', () {
    final t = DateTime(2026, 12, 1);
    final pts = [pt(t, 0, 10), pt(t, 30, 20)];
    expect(chartValueAt(pts, t.subtract(const Duration(minutes: 1))), isNull);
    expect(chartValueAt(pts, t.add(const Duration(minutes: 20))), 10);
    expect(chartValueAt(pts, t.add(const Duration(minutes: 50))), 20);
    expect(chartValueAt(pts, t.add(const Duration(hours: 5))), isNull);
  });

  testWidgets('it loads, draws its legend and answers the span choice', (tester) async {
    final app = await appState(tester);
    var asked = 0;
    await tester.pumpWidget(
      host(
        app,
        UsageChart(
          usage: usage(),
          fetch: () async {
            asked++;
            return sample();
          },
        ),
      ),
    );
    expect(
      find.byType(CircularProgressIndicator).evaluate().isNotEmpty ||
          find.text('기록이 쌓이면 여기에 그래프가 표시됩니다').evaluate().isEmpty,
      isTrue,
    );
    await tester.pump();
    await tester.pump();
    expect(asked, 1);
    expect(find.text('5시간'), findsOneWidget);
    expect(find.text('주간'), findsOneWidget);
    await tester.tap(find.text('7일'));
    await tester.pump();
    expect(asked, 1, reason: 'the span is cut on the device');
    expect(find.text('5시간'), findsOneWidget);
    // Touch-drag shows the values at that point.
    await tester.tapAt(tester.getCenter(find.byType(CustomPaint).last));
    await tester.pump();
  });

  testWidgets('too little data and failure say so', (tester) async {
    final app = await appState(tester);
    await tester.pumpWidget(host(app, UsageChart(usage: usage(), fetch: () async => [])));
    await tester.pump();
    await tester.pump();
    expect(find.text('기록이 쌓이면 여기에 그래프가 표시됩니다'), findsOneWidget);
    await tester.pumpWidget(
      host(app, UsageChart(key: const ValueKey('b'), usage: usage(), fetch: () async => throw 'x')),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('그래프를 불러오지 못했습니다'), findsOneWidget);
  });

  testWidgets('switched off, it asks for nothing; switched on, it does', (tester) async {
    final mem = Mem();
    final app = await appState(tester, mem);
    app.setUsageGraph(false);
    var asked = 0;
    Future<List<UsageSeries>> fetch() async {
      asked++;
      return sample();
    }

    await tester.pumpWidget(host(app, UsageChart(usage: usage(), fetch: fetch)));
    await tester.pump();
    expect(asked, 0);
    expect(find.text('시간별 사용량'), findsNothing);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    expect(mem.data['pref:usageGraph'], 'false');
    app.setUsageGraph(true);
    await tester.pump();
    await tester.pump();
    expect(asked, 1);
    expect(find.text('시간별 사용량'), findsOneWidget);
    // Kept across launches, on by default.
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final again = (await tester.runAsync(() => AppState.forTest(AppStorage(mem), key)))!;
    expect(again.usageGraph, isTrue);
    app.setUsageGraph(false);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    final off = (await tester.runAsync(() => AppState.forTest(AppStorage(mem), key)))!;
    expect(off.usageGraph, isFalse);
  });

  testWidgets('the switch changes the preference at once', (tester) async {
    final app = await appState(tester);
    await tester.pumpWidget(host(app, const UsageGraphSwitch(), width: 500));
    expect(app.usageGraph, isTrue);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(app.usageGraph, isFalse);
  });

  testWidgets('a late answer for another row is not shown; a refresh keeps the graph', (tester) async {
    final app = await appState(tester);
    final slow = Completer<List<UsageSeries>>();
    Widget chart(String k, Future<List<UsageSeries>> Function() f, [DateTime? at]) =>
        host(app, UsageChart(key: ValueKey(k), usage: usage(at), fetch: f));
    await tester.pumpWidget(chart('a', () => slow.future));
    await tester.pump();
    await tester.pumpWidget(chart('b', () async => []));
    await tester.pump();
    await tester.pump();
    slow.complete(sample());
    await tester.pump();
    expect(find.text('기록이 쌓이면 여기에 그래프가 표시됩니다'), findsOneWidget);
    expect(find.text('주간'), findsNothing);

    // The same row with newer usage asks again, with the old graph standing.
    final next = Completer<List<UsageSeries>>();
    var n = 0;
    Future<List<UsageSeries>> f() {
      n++;
      return n == 1 ? Future.value(sample()) : next.future;
    }

    await tester.pumpWidget(chart('c', f));
    await tester.pump();
    await tester.pump();
    expect(find.text('주간'), findsOneWidget);
    await tester.pumpWidget(chart('c', f, DateTime(2026, 12, 2)));
    await tester.pump();
    expect(n, 2);
    expect(find.text('주간'), findsOneWidget, reason: 'no flicker while it refreshes');
    next.complete([]);
    await tester.pump();
  });

  testWidgets('it fits a narrow, short window', (tester) async {
    final app = await appState(tester);
    await tester.binding.setSurfaceSize(const Size(240, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final s = sample();
    await tester.pumpWidget(
      host(
        app,
        UsageChart(
          usage: usage(),
          fetch: () async => [...s, UsageSeries(minutes: 10080, label: 'Gemini 아주 긴 이름', points: s[0].points)],
        ),
        width: 240,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.bySemanticsLabel(RegExp('사용량 그래프')), findsOneWidget);
  });
}

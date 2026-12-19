import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/layered_bar.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/usage.dart';

UsageWindow _w(int minutes, double used, [String label = '']) =>
    UsageWindow(minutes: minutes, usedPercent: used, label: label);

Widget _bar(UsageWindow a, UsageWindow b, {Brightness brightness = Brightness.dark}) => MaterialApp(
  theme: buildTheme(brightness),
  home: Scaffold(
    body: Center(
      child: LayeredBar(short: a, long: b),
    ),
  ),
);

/// The fills of the bar, back to front, as (colour, left, width).
List<(Color, double, double)> _fills(WidgetTester tester) {
  final bar = tester.getTopLeft(find.byType(LayeredBar));
  return [
    for (final d
        in tester
            .widgetList<DecoratedBox>(find.descendant(of: find.byType(LayeredBar), matching: find.byType(DecoratedBox)))
            .skip(1))
      if (d.decoration is BoxDecoration && (d.decoration as BoxDecoration).color != null)
        (
          (d.decoration as BoxDecoration).color!,
          tester.getTopLeft(find.byWidget(d)).dx - bar.dx,
          tester.getSize(find.byWidget(d)).width,
        ),
  ];
}

void main() {
  test('the pair is the two limits with no name', () {
    expect(limitPair([_w(10080, 77), _w(300, 83)])!.short.minutes, 300);
    expect(limitPair([_w(300, 1), _w(10080, 2), _w(10080, 3, 'Fable')])!.long.usedPercent, 2);
    expect(limitPair([_w(300, 1)]), isNull);
    expect(limitPair([_w(10080, 1, 'Gemini'), _w(300, 1, 'Claude·GPT')]), isNull);
    expect(limitPair([_w(300, 1), _w(300, 2)]), isNull);
  });

  for (final b in Brightness.values) {
    testWidgets('both orders, equal, 0 and 100 ($b)', (tester) async {
      final p = b == Brightness.dark ? Palette.dark : Palette.light;
      // The week more used: the 5 hours in front, over the week.
      await tester.pumpWidget(_bar(_w(300, 50), _w(10080, 80), brightness: b));
      var f = _fills(tester);
      expect(f.map((e) => e.$1), [p.amber.withValues(alpha: backFillAlpha), p.amber]);
      expect(f[0].$3, closeTo(36 * 0.8, 0.01));
      expect(f[1].$2, 0);
      expect(f[1].$3, closeTo(36 * 0.5, 0.01));
      // The 5 hours more used: the week in front, in the fuller one's colour.
      await tester.pumpWidget(_bar(_w(300, 83), _w(10080, 77), brightness: b));
      f = _fills(tester);
      expect(f.map((e) => e.$1), [p.amber.withValues(alpha: backFillAlpha), p.amber]);
      expect(f[0].$3 - f[1].$3, greaterThan(1), reason: '83 and 77 read as two');
      // Equal: one covers the other; the percents beside tell both.
      await tester.pumpWidget(_bar(_w(300, 77), _w(10080, 77), brightness: b));
      f = _fills(tester);
      expect(f[0].$3, closeTo(36 * 0.77, 0.01));
      expect(f[1].$3, f[0].$3);
      expect(tester.getSize(find.byType(LayeredBar)).height, 6);
      // 0 and 100.
      await tester.pumpWidget(_bar(_w(300, 0), _w(10080, 100), brightness: b));
      f = _fills(tester);
      expect(f[0].$3, 36);
      expect(f[1].$3, 0);
      await tester.pumpWidget(_bar(_w(300, 100), _w(10080, 100), brightness: b));
      expect(tester.takeException(), isNull);
      f = _fills(tester);
      expect(f.map((e) => e.$1), [p.red.withValues(alpha: backFillAlpha), p.red]);
    });
  }

  testWidgets('it says both limits to a screen reader', (tester) async {
    final h = tester.ensureSemantics();
    await tester.pumpWidget(_bar(_w(300, 83), _w(10080, 77)));
    expect(find.bySemanticsLabel('5시간 83%, 주간 77%'), findsOneWidget);
    h.dispose();
  });

  Future<ServerConn> conn(WidgetTester tester, List<List<Map<String, dynamic>>> windows) async {
    final c = ServerConn(
      profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
      identity: (await tester.runAsync(DhKeyPair.generate))!,
      deviceName: 't',
      onProfileChanged: () async {},
    );
    c.usage = [
      for (final (i, w) in windows.indexed) AgentUsage.fromJson({'agent': i == 0 ? 'claude' : 'codex', 'windows': w}),
    ];
    return c;
  }

  Map<String, dynamic> j(int m, double u, [String label = '']) => {'minutes': m, 'usedPercent': u, 'label': label};

  testWidgets('the footer: a layered bar for the pair, the fullest bar for the rest; narrow without overflow', (
    tester,
  ) async {
    Widget foot(ServerConn c, double width) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: width,
            child: UsageFooter(conn: c),
          ),
        ),
      ),
    );
    // Three windows: the pair without a name is in the line.
    var c = await conn(tester, [
      [j(300, 83), j(10080, 77), j(10080, 99, 'Fable')],
    ]);
    await tester.pumpWidget(foot(c, 260));
    expect(find.byType(LayeredBar), findsOneWidget);
    expect(find.textContaining('83%', findRichText: true), findsOneWidget);
    expect(find.textContaining('99%', findRichText: true), findsNothing);
    expect(find.text('● 83% · ● 77%', findRichText: true), findsOneWidget);
    // One window, and labelled groups: the bar of the fullest.
    c = await conn(tester, [
      [j(300, 40)],
      [j(10080, 1.3, 'Gemini'), j(300, 0, 'Claude·GPT')],
    ]);
    await tester.pumpWidget(foot(c, 260));
    expect(find.byType(LayeredBar), findsNothing);
    expect(find.text('40%'), findsOneWidget);
    // The narrowest sidebar (200), and a line of only one agent in less.
    for (final (w, both) in [(200.0, true), (220.0, true), (140.0, false)]) {
      c = await conn(tester, [
        [j(300, 95), j(10080, 40)],
        if (both) [j(10080, 20)],
      ]);
      await tester.pumpWidget(foot(c, w));
      expect(tester.takeException(), isNull, reason: 'width $w');
      expect(tester.getSize(find.byType(UsageFooter)).height, lessThan(40));
    }
  });
}

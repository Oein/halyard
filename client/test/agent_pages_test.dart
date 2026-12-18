// A subagent's panel (AgentScreen) opens on the newest page of its
// conversation, loads older ones as the user scrolls up, and polls only for
// what is new.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/agents.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

/// Replies to session.agent as the server does (agentpage.go).
class _Server extends ServerConn {
  _Server(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  /// Knows paging; one from before it ignores the fields.
  bool paged = true;
  bool running = true;
  int version = 1; // goes up when the transcript is rewritten
  List<Map<String, dynamic>> events = [];
  final asked = <Map<String, dynamic>>[];
  final sent = <int>[]; // events in each reply
  bool failOlder = false;

  /// Holds the replies with older pages back until completed.
  Completer<void>? holdOlder;

  List<Map<String, dynamic>> get older => [
    for (final a in asked)
      if (a['beforeSeq'] != null) a,
  ];

  void addCalls(int n) {
    for (; n > 0; n--) {
      final seq = events.length + 1;
      events.add({
        'seq': seq,
        'kind': 'tool_use',
        'toolUseId': 'tu$seq',
        'toolName': 'Bash',
        'sidechain': true,
        'input': {'command': 'echo $seq', 'description': 'call $seq'},
      });
      events.add({
        'seq': seq + 1,
        'kind': 'tool_result',
        'toolUseId': 'tu$seq',
        'sidechain': true,
        'text': 'OUTPUT-$seq.',
      });
    }
  }

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method != 'session.agent') return method.endsWith('.list') ? const [] : {};
    final p = params as Map<String, dynamic>;
    asked.add(p);
    final r = _reply(p);
    if (p['beforeSeq'] != null) {
      await holdOlder?.future;
      if (failOlder) throw Exception('connection lost');
    }
    sent.add((r['events'] as List).length);
    return r;
  }

  Map<String, dynamic> _reply(Map<String, dynamic> p) {
    final agent = {'id': 'a1', 'type': 'Explore', 'description': 'Explore the repo', 'running': running};
    if (!paged) return {'agent': agent, 'events': List.of(events)};
    String markOf(List<Map<String, dynamic>> e) => '${e.isEmpty ? 0 : e.last['seq']}-$version';
    var evs = events;
    var before = p['beforeSeq'] as int?;
    var reset = false;
    if (p['mark'] case final String mark) {
      final had = int.parse(mark.split('-').first);
      if (mark != '$had-$version') {
        (reset, before) = (true, null);
      } else if (before == null) {
        return {
          'agent': agent,
          'events': [...evs.where((e) => (e['seq'] as int) > had)],
          'mark': markOf(evs),
        };
      }
    }
    if (before != null) evs = [...evs.where((e) => (e['seq'] as int) < before!)];
    final limit = p['limit'] as int;
    final page = evs.length > limit ? evs.sublist(evs.length - limit) : List.of(evs);
    return {
      'agent': agent,
      'events': page,
      'mark': markOf(evs),
      if (page.length < evs.length) 'hasOlder': true,
      if (reset) 'reset': true,
    };
  }
}

void main() {
  Future<_Server> server(WidgetTester tester) async => _Server((await tester.runAsync(DhKeyPair.generate))!);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester, _Server s) async {
    await tester.binding.setSurfaceSize(const Size(900, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: AgentScreen(ctl: s.controller('s'), agent: AgentInfo.fromJson({'id': 'a1', 'running': true})),
      ),
    );
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }

  Future<void> poll(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
  }

  List<TimelineItem> items(WidgetTester tester) => tester.widget<TimelineList>(find.byType(TimelineList)).items;
  List<int> seqs(WidgetTester tester) => [for (final i in items(tester)) i.seq];
  List<int> calls(int from, int to) => [for (var seq = from; seq < to; seq += 2) seq];
  ScrollPosition position(WidgetTester tester) =>
      tester.widget<TimelineList>(find.byType(TimelineList)).controller!.position;

  /// A call's row near the middle of the screen, and where it is.
  (Finder, double) marker(WidgetTester tester) {
    for (final e in find.textContaining(RegExp(r'^echo \d+$')).evaluate()) {
      final row = find.text((e.widget as Text).data!).first;
      final y = tester.getTopLeft(row).dy;
      if (y > 250 && y < 600) return (row, y);
    }
    throw StateError('no row in the middle');
  }

  testWidgets('scrolling up loads older pages in place, to the start', (tester) async {
    final s = await server(tester);
    s.events.add({'seq': 1, 'kind': 'user', 'text': 'look around', 'sidechain': true});
    s.addCalls(350); // 701 events: pages of 300, 200, 200, 1
    await open(tester, s);
    expect(s.asked.single, {'id': 's', 'agentId': 'a1', 'limit': 300});
    // 402 to 701. 402 is a call; the page before it begins with 202.
    expect(seqs(tester), calls(402, 702));

    s.holdOlder = Completer();
    position(tester).jumpTo(position(tester).maxScrollExtent - 200);
    await settle(tester);
    final (row, _) = marker(tester);
    await tester.tap(row);
    await settle(tester);
    final opened = find.textContaining('OUTPUT-');
    expect(opened, findsWidgets);
    final y = tester.getTopLeft(row).dy;
    s.holdOlder!.complete();
    await settle(tester);
    expect(seqs(tester), calls(202, 702));
    expect(opened, findsWidgets, reason: 'the opened row closed when older ones came');
    expect(tester.getTopLeft(row).dy, closeTo(y, 0.01));

    for (var i = 0; i < 4; i++) {
      position(tester).jumpTo(position(tester).maxScrollExtent);
      await settle(tester);
    }
    expect(seqs(tester), [1, ...calls(2, 702)]);
    expect(find.text('look around', findRichText: true), findsWidgets);
    expect(find.text('이전 메시지 불러오기'), findsNothing);
    expect(s.older.length, 3);
    await close(tester);
  });

  testWidgets('prepending older rows does not move what is on screen', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    s.holdOlder = Completer();
    await open(tester, s);
    position(tester).jumpTo(position(tester).maxScrollExtent - 200);
    await settle(tester);
    expect(s.older.length, 1);
    final (row, y) = marker(tester);
    s.holdOlder!.complete();
    await settle(tester);
    expect(seqs(tester), calls(201, 701));
    expect(tester.getTopLeft(row).dy, closeTo(y, 0.01));
    await close(tester);
  });

  testWidgets('a call and its result on different pages make one row', (tester) async {
    final s = await server(tester);
    s.events.add({'seq': 1, 'kind': 'user', 'text': 'go'});
    s.events.add({'seq': 2, 'kind': 'assistant_text', 'text': 'ok'});
    s.events.add({'seq': 3, 'kind': 'assistant_text', 'text': 'on it'});
    s.events.add({'seq': 4, 'kind': 'assistant_text', 'text': 'now'});
    s.addCalls(199); // 402 events, calls on odd seqs
    s.events.add({'seq': 403, 'kind': 'assistant_text', 'text': 'end'});
    await open(tester, s); // 104 to 403: 104 is the result of 103
    expect(seqs(tester).first, 105, reason: 'a result alone makes no row');
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(seqs(tester), [1, 2, 3, 4, ...calls(5, 403), 403]);
    final row = items(tester).firstWhere((i) => i.seq == 103) as ToolItem;
    expect(row.result?.text, 'OUTPUT-103.');
    await close(tester);
  });

  testWidgets('polls fetch only what is new and keep the older pages', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    await open(tester, s);
    position(tester).jumpTo(position(tester).maxScrollExtent - 100);
    await settle(tester);
    expect(seqs(tester), calls(201, 701));

    await poll(tester);
    expect(s.sent.last, 0, reason: 'nothing new, nothing sent');
    final (row, _) = marker(tester);
    await tester.tap(row);
    await settle(tester);
    expect(find.textContaining('OUTPUT-'), findsWidgets);
    final now = tester.getTopLeft(row).dy;

    s.addCalls(250); // more than a page
    s.sent.clear();
    await poll(tester);
    expect(s.sent.where((n) => n > 0), [500]);
    expect(seqs(tester), calls(201, 1201));
    expect(tester.getTopLeft(row).dy, closeTo(now, 0.01), reason: 'new rows below moved the one being read');
    expect(find.textContaining('OUTPUT-'), findsWidgets, reason: 'the opened row closed');
    await close(tester);
  });

  testWidgets('events that come while an older page loads are kept', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    s.holdOlder = Completer();
    await open(tester, s);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    s.addCalls(3);
    await poll(tester);
    expect(seqs(tester), calls(401, 707));
    // The agent ends: the page under way was read before that, the last
    // events come with the next poll.
    s.addCalls(1);
    s.running = false;
    s.holdOlder!.complete();
    await settle(tester);
    expect(seqs(tester), calls(201, 707));
    await poll(tester);
    expect(seqs(tester), calls(201, 709));
    expect(find.text('완료'), findsOneWidget);
    final asked = s.asked.length;
    await poll(tester);
    expect(s.asked.length, asked, reason: 'an agent that ended is not polled');
    // Its older pages still load.
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(seqs(tester), calls(1, 709));
    await close(tester);
  });

  testWidgets('a rewritten transcript replaces everything', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    await open(tester, s);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(seqs(tester), calls(201, 701));
    // An older page asked of the old one comes after the new one is here.
    s.holdOlder = Completer();
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(s.older.length, 2);
    s.version++;
    s.events.clear();
    s.addCalls(10);
    await poll(tester);
    expect(seqs(tester), calls(1, 21));
    s.holdOlder!.complete();
    await settle(tester);
    expect(seqs(tester), calls(1, 21), reason: 'a page of the old transcript was added to the new one');
    expect(find.text('이전 메시지 불러오기'), findsNothing);
    await close(tester);
  });

  testWidgets('an older page can tell that the transcript was rewritten', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    s.running = false;
    await open(tester, s);
    s.version++;
    s.events.removeRange(500, 700);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(seqs(tester).last, 499);
    for (var i = 0; i < 3; i++) {
      position(tester).jumpTo(position(tester).maxScrollExtent);
      await settle(tester);
    }
    expect(seqs(tester), calls(1, 501));
    await close(tester);
  });

  testWidgets('a server from before paging sends everything, once', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    s.paged = false;
    await open(tester, s);
    expect(seqs(tester), calls(1, 701));
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(
      find.descendant(of: find.byType(TimelineList), matching: find.byType(CircularProgressIndicator)),
      findsNothing,
    );
    expect(find.text('이전 메시지 불러오기'), findsNothing);
    s.addCalls(1);
    await poll(tester);
    expect(seqs(tester), calls(1, 703));
    expect(s.older, isEmpty);

    // Updated while the panel is open, and back.
    s.paged = true;
    await poll(tester);
    expect(seqs(tester), calls(403, 703));
    s.paged = false;
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(seqs(tester), calls(1, 703));
    await close(tester);
  });

  testWidgets('a failed page keeps the conversation and can be tried again', (tester) async {
    final s = await server(tester)
      ..addCalls(350);
    s.failOlder = true;
    await open(tester, s);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(s.older.length, 1);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await settle(tester);
    expect(find.textContaining('이전 메시지를 불러오지 못했습니다'), findsOneWidget);
    expect(seqs(tester), calls(401, 701));
    // Not asked again by itself.
    position(tester).jumpTo(position(tester).maxScrollExtent - 50);
    position(tester).jumpTo(position(tester).maxScrollExtent);
    await poll(tester);
    expect(s.older.length, 1);
    s.failOlder = false;
    await tester.tap(find.text('다시 시도'));
    await settle(tester);
    expect(seqs(tester), calls(201, 701));
    expect(find.textContaining('이전 메시지를 불러오지 못했습니다'), findsNothing);
    await close(tester);
  });

  for (final kind in ['title', 'assistant_text']) {
    testWidgets('older events are reachable when the first page shows little ($kind)', (tester) async {
      final s = await server(tester)
        ..addCalls(20);
      // Titles make no row: the page shows one row, or none.
      for (var seq = 41; seq < 340; seq++) {
        s.events.add({'seq': seq, 'kind': 'title', 'text': 't'});
      }
      s.events.add({'seq': 340, 'kind': kind, 'text': 'the end'});
      await open(tester, s);
      expect(find.text('아직 아무것도 하지 않았습니다'), findsNothing);
      await tester.tap(find.text('이전 메시지 불러오기'));
      await settle(tester);
      expect(seqs(tester).take(20), calls(1, 41));
      await close(tester);
    });
  }
}

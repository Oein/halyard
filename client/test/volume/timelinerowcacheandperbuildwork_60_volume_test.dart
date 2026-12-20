// A long session with large Edit/Write/Read calls on screen while new
// events keep arriving: does a new event rebuild every visible tool row
// (and redo its line counts over the whole input), or are rows kept?
// Finding: buildItems makes new TimelineItems on every revision, so
// TimelineList's identity-keyed row cache never hits; every visible row and
// every kept-alive opened row (Edits open by default) is rebuilt per event.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/sticky_fold.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';
import 'package:remote_cl/ui/widgets.dart';

int _seq = 1;
TimelineEvent _ev(String kind, {String text = '', String? name, Map<String, dynamic>? input, String? id}) =>
    TimelineEvent(seq: _seq++, kind: kind, text: text, toolName: name, input: input, toolUseId: id, uuid: 'u$_seq');

final _list = ValueNotifier<List<TimelineItem>>(const []);

/// The host, built once; [_list] swaps the items alone (as session_view does).
Widget _host(List<TimelineItem> items) {
  _list.value = items;
  return _app;
}

final Widget _app = MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(
    body: AttachmentScope(
      load: (_) async => Uint8List(0),
      read: (_, _) async => Uint8List(0),
      child: ChatActions(
        onRewind: null,
        agents: const [],
        workflows: const [],
        onOpenAgent: (_) {},
        onOpenWorkflow: (_) {},
        child: StickyFold(
          child: ValueListenableBuilder(
            valueListenable: _list,
            builder: (_, items, _) => TimelineList(items: items, padding: const EdgeInsets.fromLTRB(8, 6, 8, 8)),
          ),
        ),
      ),
    ),
  ),
);

/// The timeline's list is a ListView of its own kind, which byType misses.
final _listView = find.byWidgetPredicate((w) => w is ListView);

List<TimelineItem> _items(List<TimelineEvent> evs) => buildItems(evs, {
  for (final e in evs)
    if (e.kind == EventKind.toolResult && e.toolUseId != null) e.toolUseId!: e,
});

String _big(int lines, String tag) => [for (var i = 0; i < lines; i++) '$tag line $i: ${'x' * 30}'].join('\n');

void main() {
  testWidgets('a new event keeps the visible large tool rows instead of rebuilding them', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);

    final evs = <TimelineEvent>[_ev(EventKind.user, text: 'refactor it')];
    // Large Edits (default-open: old_string <= 12 lines, new_string ~100 KB),
    // a big Write and a big Read, all on screen at the bottom.
    for (var k = 0; k < 4; k++) {
      final id = 'e$k';
      evs.add(
        _ev(
          EventKind.toolUse,
          name: 'Edit',
          id: id,
          input: {'file_path': '/a/f$k.dart', 'old_string': _big(10, 'old$k'), 'new_string': _big(2500, 'new$k')},
        ),
      );
      evs.add(_ev(EventKind.toolResult, id: id, text: 'ok'));
    }
    evs.add(
      _ev(EventKind.toolUse, name: 'Write', id: 'w', input: {'file_path': '/a/w.dart', 'content': _big(2500, 'w')}),
    );
    evs.add(_ev(EventKind.toolResult, id: 'w', text: 'ok'));
    evs.add(_ev(EventKind.toolUse, name: 'Read', id: 'r', input: {'file_path': '/a/r.dart'}));
    evs.add(_ev(EventKind.toolResult, id: 'r', text: _big(2500, 'r')));

    final items0 = _items(evs);
    await tester.pumpWidget(_host(items0));
    await tester.pump();

    final before = tester.widgetList<ToolRow>(find.byType(ToolRow)).toList();
    expect(before, isNotEmpty);

    // Same items again (a status update): rows are kept.
    var sw = Stopwatch()..start();
    await tester.pumpWidget(_host(items0.toList()));
    sw.stop();
    final sameMs = sw.elapsedMicroseconds / 1000;

    // One more event (the session's revision moves on): session_view calls
    // buildItems again, as it does on every revision.
    final more = [...evs, _ev(EventKind.assistantText, text: 'done')];
    sw = Stopwatch()..start();
    await tester.pumpWidget(_host(_items(more)));
    final newEventMs = sw.elapsedMicroseconds / 1000;

    // Cost of the line counting the headers redo, alone.
    final edit = evs[1];
    final sw2 = Stopwatch()..start();
    for (var i = 0; i < 100; i++) {
      toolLineCounts(edit.toolName, edit.input);
    }
    final countMs = sw2.elapsedMicroseconds / 100 / 1000;

    // Per-frame cost, averaged: the same list again (rows kept) against a
    // fresh buildItems list of the same events (every row rebuilt).
    Future<double> avg(List<TimelineItem> Function() make) async {
      final w = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        _host(make());
        await tester.pump();
      }
      return w.elapsedMicroseconds / 20 / 1000;
    }

    final itemsM = _items(more);
    await tester.pumpWidget(_host(itemsM));
    final keptMs = await avg(() => itemsM);
    final rebuiltMs = await avg(() => _items(more));
    // ignore: avoid_print
    print('avg frame, rows kept ${keptMs.toStringAsFixed(2)} ms, rows rebuilt ${rebuiltMs.toStringAsFixed(2)} ms');
    final after = tester.widgetList<ToolRow>(find.byType(ToolRow)).toList();
    final kept = [
      for (final w in after)
        if (before.any((b) => identical(b, w))) w,
    ];
    // ignore: avoid_print
    print(
      'visible tool rows ${after.length}, kept after a new event ${kept.length}; '
      'pump with same items ${sameMs.toStringAsFixed(1)} ms, after new event ${newEventMs.toStringAsFixed(1)} ms; toolLineCounts on a 100 KB edit '
      '${countMs.toStringAsFixed(3)} ms',
    );
    expect(kept.length, after.length, reason: 'every visible tool row was rebuilt by an unrelated new event');
  });

  testWidgets('opened rows kept alive after scrolling a long session: cost of a new event', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    final evs = <TimelineEvent>[_ev(EventKind.user, text: 'go')];
    for (var k = 0; k < 150; k++) {
      final id = 'e$k';
      evs.add(
        _ev(
          EventKind.toolUse,
          name: 'Edit',
          id: id,
          input: {'file_path': '/a/f$k.dart', 'old_string': _big(5, 'old$k'), 'new_string': _big(2000, 'new$k')},
        ),
      );
      evs.add(_ev(EventKind.toolResult, id: id, text: 'ok'));
    }
    final items = _items(evs);
    await tester.pumpWidget(_host(items));
    // Scroll up through the whole session, then back down.
    for (var i = 0; i < 400; i++) {
      await tester.drag(_listView, const Offset(0, 600));
      await tester.pump();
    }
    final alive = tester.widgetList(find.byType(ToolRow, skipOffstage: false)).length;
    for (var i = 0; i < 400; i++) {
      await tester.drag(_listView, const Offset(0, -600));
      await tester.pump();
    }
    Future<double> avg(List<TimelineItem> Function() make) async {
      final w = Stopwatch()..start();
      for (var i = 0; i < 10; i++) {
        _host(make());
        await tester.pump();
      }
      return w.elapsedMicroseconds / 10 / 1000;
    }

    final before = tester.widgetList<ToolRow>(find.byType(ToolRow, skipOffstage: false)).toList();
    final w = Stopwatch()..start();
    // One new event (an assistant line), as session_view rebuilds the list on every revision.
    final more = _items([...evs, _ev(EventKind.assistantText, text: 'done')]);
    _host(more);
    await tester.pump();
    final newEventMs = w.elapsedMicroseconds / 1000;
    final rebuiltMs = await avg(() => _items(evs));
    final after = tester.widgetList<ToolRow>(find.byType(ToolRow, skipOffstage: false)).toList();
    final kept = after.where((a) => before.any((b) => identical(a, b))).length;
    // ignore: avoid_print
    print(
      'tool rows built after scrolling $alive, still built at bottom ${after.length}, kept after a new event $kept; '
      'frame for one new event ${newEventMs.toStringAsFixed(1)} ms, avg frame with every row rebuilt '
      '${rebuiltMs.toStringAsFixed(1)} ms',
    );
    expect(kept, before.length, reason: 'a new event rebuilt every kept-alive opened tool row in the session');
  });

  testWidgets('phone drops offscreen default-open diffs in a long history', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    final events = <TimelineEvent>[
      for (var i = 0; i < 80; i++)
        _ev(
          EventKind.toolUse,
          name: 'Edit',
          id: 'phone-$i',
          input: {'file_path': '/a/f$i.dart', 'old_string': 'before', 'new_string': 'after'},
        ),
    ];
    await tester.pumpWidget(_host(_items(events)));
    for (var i = 0; i < 16; i++) {
      await tester.drag(_listView, const Offset(0, 360));
      await tester.pump();
    }
    // The drags did scroll it, or there was nothing to drop.
    final scroll = tester.state<ScrollableState>(find.descendant(of: _listView, matching: find.byType(Scrollable)).first);
    expect(scroll.position.pixels, greaterThan(2000));
    final retained = tester.widgetList(find.byType(ToolRow, skipOffstage: false)).length;
    expect(retained, inInclusiveRange(1, 23));
  });
}

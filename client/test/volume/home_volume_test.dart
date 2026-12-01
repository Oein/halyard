// Large volumes on the home screen: the command palette with many entries
// on phones with the keyboard up, many tabs, many splits, long server
// names and many servers in the server menu.
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/home_screen.dart';
import 'package:remote_cl/ui/palette.dart';
import 'package:remote_cl/ui/split_layout.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, {String name = 't', String url = 'http://127.0.0.1:1'})
    : super(
        profile: ServerProfile(serverId: 'x', name: name, url: url, serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

void main() {
  late AppState state;

  Future<_Conn> conn(WidgetTester tester, {String name = 't', String url = 'http://127.0.0.1:1'}) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final c = _Conn(key, name: name, url: url);
    c.projects = [
      for (var i = 0; i < 200; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
    ];
    for (var i = 0; i < 800; i++) {
      c.sessions['s$i'] = SessionInfo.fromJson({
        'id': 's$i',
        'title': 'session $i ${'long title ' * 8}',
        'state': i < 30 ? 'waiting' : 'idle',
        'projectId': 'p${i % 200}',
        'lastActiveAt': DateTime.now().subtract(Duration(minutes: i)).toUtc().toIso8601String(),
      });
    }
    return c;
  }

  List<String> collect() {
    final errors = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (d) {
      final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(1).join().trim();
      errors.add('${d.exceptionAsString().split('\n').first} @ ${where.replaceAll(RegExp(r'.*lib/ui/'), '')}');
    };
    addTearDown(() => FlutterError.onError = old);
    return errors;
  }

  Future<void> safe(Future<void> Function() body) async {
    try {
      await body();
    } catch (e, st) {
      // ignore: avoid_print
      print('threw: $e\n${st.toString().split('\n').take(8).join('\n')}');
    }
  }

  void view(WidgetTester tester, Size size, {double keyboard = 0}) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
  }

  testWidgets('palette with 800 sessions: phones with the keyboard up, small desktop', (tester) async {
    for (final (size, kb, desktop) in [
      (const Size(390, 844), 336.0, false),
      (const Size(375, 667), 260.0, false),
      (const Size(844, 390), 0.0, false),
      (const Size(844, 390), 200.0, false),
      (const Size(820, 1180), 400.0, false),
      (const Size(1000, 640), 0.0, true),
    ]) {
      debugIsDesktop = desktop;
      view(tester, size, keyboard: kb);
      final c = await conn(tester);
      final errors = collect();
      late BuildContext ctx;
      await tester.pumpWidget(
        AppScope(
          state: state,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  ctx = context;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      showPalette(ctx, conn: c, openSession: (_) {}, newSession: (_) {}, addProject: () {}, openSettings: () {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final list = find.byType(ListView);
      final rect = list.evaluate().isEmpty ? null : tester.getRect(list.first);
      final field = tester.getRect(find.byType(TextField));
      // Scroll to the last row and see where it lands.
      String last = '';
      if (rect != null) {
        await tester.drag(list.first, const Offset(0, -5000));
        await tester.pump();
        final rows = find.descendant(of: list.first, matching: find.byType(InkWell));
        final lastRow = tester.getRect(rows.last);
        last = 'last row bottom ${lastRow.bottom.toStringAsFixed(0)}';
      }
      // ignore: avoid_print
      print(
        'palette $size kb=$kb: field ${field.top.toStringAsFixed(0)}..${field.bottom.toStringAsFixed(0)}, '
        'list ${rect?.top.toStringAsFixed(0)}..${rect?.bottom.toStringAsFixed(0)}, keyboard top ${size.height - kb}, '
        '$last, width ${rect?.width}, errors $errors',
      );
      await tester.pumpWidget(const SizedBox());
      debugIsDesktop = null;
    }
  });

  Widget home(ServerConn c) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: HomeScreen(conn: c),
    ),
  );

  testWidgets('40 tabs on a 1000x640 desktop: the newly opened tab is in sight', (tester) async {
    await safe(() async {
      view(tester, const Size(1000, 640));
      final c = await conn(tester);
      final layout = PaneLayout();
      for (var i = 0; i < 40; i++) {
        layout.open('s$i');
      }
      layout.focused.selected = 's0';
      c.layout = layout;
      final errors = collect();
      await tester.pumpWidget(home(c));
      await tester.pump();
      await tester.pump();
      // Ctrl+Shift+Tab from the first tab: to the last one.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      final barFinder = find.byWidgetPredicate((w) => w is ListView && w.scrollDirection == Axis.horizontal);
      final bar = tester.getRect(barFinder.first);
      final inBar = find.descendant(of: barFinder.first, matching: find.textContaining('session '));
      // ignore: avoid_print
      print('tab texts built in bar: ${inBar.evaluate().length}');
      final tab = find.descendant(of: barFinder.first, matching: find.textContaining('session 39 '));
      final visible = tab.evaluate().isNotEmpty && bar.overlaps(tester.getRect(tab.last));
      // ignore: avoid_print
      print('tabs: bar $bar, selected ${layout.focused.selected}, tab 39 in sight: $visible, errors $errors');
      // A mouse wheel (vertical) over the tab bar.
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: barFinder.first, matching: find.byType(Scrollable)).first,
      );
      final before = scrollable.position.pixels;
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(bar.center));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 300)));
      await tester.pump();
      // ignore: avoid_print
      print('tabs: wheel moved the bar from $before to ${scrollable.position.pixels}');
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('splitting again and again on a 1000x640 desktop', (tester) async {
    await safe(() async {
      view(tester, const Size(1000, 640));
      final c = await conn(tester);
      final layout = PaneLayout();
      for (var i = 0; i < 8; i++) {
        layout.open('s$i');
      }
      for (var i = 1; i < 8; i++) {
        layout.split(layout.focused, SplitSide.right, move: 's$i');
      }
      c.layout = layout;
      final errors = collect();
      await tester.pumpWidget(home(c));
      await tester.pump();
      await tester.pump();
      // ignore: avoid_print
      print('8 panes side by side: ${errors.length} errors, first: ${errors.toSet().toList()}');
      final l2 = PaneLayout();
      for (var i = 0; i < 8; i++) {
        l2.open('s$i');
      }
      for (var i = 1; i < 8; i++) {
        l2.split(l2.focused, SplitSide.down, move: 's$i');
      }
      c.layout = l2;
      errors.clear();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(home(c));
      await tester.pump();
      await tester.pump();
      // ignore: avoid_print
      print('8 panes stacked: ${errors.length} errors, first: ${errors.toSet().toList()}');
      await tester.pumpWidget(const SizedBox());
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('title bar: a long server name and address, many servers, many waiting', (tester) async {
    await safe(() async {
      view(tester, const Size(1000, 640));
      final c = await conn(
        tester,
        name: 'my-extremely-long-server-hostname-that-goes-on-and-on.example.internal',
        url: 'https://a-very-long-tunnel-subdomain-generated-by-cloudflared-1234567890.trycloudflare.com',
      );
      for (var i = 0; i < 100; i++) {
        state.servers.add(
          ServerProfile(
            serverId: 'srv$i',
            name: 'server number $i with a really long descriptive name',
            url: 'https://tunnel-$i-abcdefghijklmnopqrstuvwxyz.trycloudflare.com',
            serverKey: Uint8List(32),
            paired: true,
          ),
        );
      }
      final errors = collect();
      await tester.pumpWidget(home(c));
      await tester.pump();
      await tester.pump();
      // ignore: avoid_print
      print('title bar: errors $errors');
      for (final w in [800.0, 640.0, 520.0]) {
        errors.clear();
        tester.view.physicalSize = Size(w, 640);
        await tester.pump();
        // ignore: avoid_print
        print('title bar at $w: errors ${errors.toSet().toList()}');
      }
      tester.view.physicalSize = const Size(1000, 640);
      await tester.pump();
      await tester.tap(find.byTooltip('서버'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final items = find.byType(PopupMenuItem<String>);
      final scroll = find.ancestor(of: items.first, matching: find.byType(SingleChildScrollView));
      final menuRect = scroll.evaluate().isEmpty ? null : tester.getRect(scroll.first);
      // ignore: avoid_print
      print(
        'server menu: ${items.evaluate().length} items built, scrollable ${scroll.evaluate().isNotEmpty}, '
        'rect $menuRect, add-server visible ${find.text('서버 추가…').hitTestable().evaluate().isNotEmpty}, errors $errors',
      );
      await tester.pumpWidget(const SizedBox());
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('big phone in landscape (wide layout) with a session open and the keyboard up', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    await safe(() async {
      for (final (size, kb) in [
        (const Size(932, 430), 0.0),
        (const Size(932, 430), 210.0),
        (const Size(852, 393), 200.0),
      ]) {
        view(tester, size, keyboard: kb);
        final c = await conn(tester);
        c.status = LinkStatus.connected;
        c.layout = PaneLayout()..open('s40');
        final errors = collect();
        await tester.pumpWidget(home(c));
        await tester.pump();
        await tester.pump();
        final field = find.byType(TextField);
        final r = field.evaluate().isEmpty ? null : tester.getRect(field.last);
        // ignore: avoid_print
        print(
          'landscape $size kb=$kb: input rect $r, keyboard top ${size.height - kb}, errors ${errors.toSet().toList()}',
        );
        await tester.pumpWidget(const SizedBox());
      }
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone home: long server name, keyboard up, offline, landscape', (tester) async {
    await safe(() async {
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      for (final (size, kb) in [
        (const Size(390, 844), 336.0),
        (const Size(390, 844), 0.0),
        (const Size(800, 360), 0.0),
        (const Size(800, 360), 200.0),
        (const Size(844, 390), 200.0),
      ]) {
        view(tester, size, keyboard: kb);
        final c = await conn(tester, name: 'my extremely long server name that keeps going and going and going');
        c.status = LinkStatus.offline;
        c.error = 'connection refused ' * 10;
        c.usage = [
          AgentUsage.fromJson({
            'agent': 'claude',
            'windows': [
              {'minutes': 300, 'usedPercent': 40},
            ],
          }),
        ];
        final errors = collect();
        await tester.pumpWidget(home(c));
        await tester.pump();
        await tester.pump();
        final title = find.text(c.profile.label);
        final h = title.evaluate().isEmpty ? null : tester.getSize(title.first).height;
        // ignore: avoid_print
        print('phone home $size kb=$kb: title height $h, errors $errors');
        await tester.pumpWidget(const SizedBox());
      }
    });
    await tester.pumpWidget(const SizedBox());
  });
}

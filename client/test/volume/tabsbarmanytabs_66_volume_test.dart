// 40 tabs in one pane on a 1000x640 desktop: the selected tab has to be in
// sight after it changes, and a plain mouse wheel over the bar scrolls it.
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

  void view(WidgetTester tester, Size size, {double keyboard = 0}) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
    addTearDown(tester.view.reset);
  }

  Widget home(ServerConn c) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: HomeScreen(conn: c),
    ),
  );

  Finder bar() => find.byWidgetPredicate((w) => w is ListView && w.scrollDirection == Axis.horizontal);

  Future<(_Conn, PaneLayout)> setup(WidgetTester tester) async {
    debugIsDesktop = true;
    addTearDown(() => debugIsDesktop = null);
    view(tester, const Size(1000, 640));
    final c = await conn(tester);
    final layout = PaneLayout();
    for (var i = 0; i < 40; i++) {
      layout.open('s$i');
    }
    layout.focused.selected = 's0';
    c.layout = layout;
    await tester.pumpWidget(home(c));
    await tester.pump();
    await tester.pump();
    return (c, layout);
  }

  bool inSight(WidgetTester tester, String label) {
    final rect = tester.getRect(bar().first);
    final tab = find.descendant(of: bar().first, matching: find.textContaining(label));
    if (tab.evaluate().isEmpty) return false;
    final r = tester.getRect(tab.last);
    // Most of the tab's title inside the bar.
    return r.left >= rect.left - 1 && r.left + 40 <= rect.right;
  }

  testWidgets('Ctrl+Shift+Tab to the last of 40 tabs brings it into sight', (tester) async {
    final (_, layout) = await setup(tester);
    expect(inSight(tester, 'session 0 '), isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    expect(layout.focused.selected, 's39');
    expect(inSight(tester, 'session 39 '), isTrue, reason: 'the selected tab s39 is off screen in the tab bar');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a plain vertical mouse wheel over a bar of 40 tabs scrolls it', (tester) async {
    await setup(tester);
    final rect = tester.getRect(bar().first);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: bar().first, matching: find.byType(Scrollable)).first,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(1000));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(rect.center));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 300)));
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    expect(scrollable.position.pixels, greaterThan(0), reason: 'the vertical wheel did not move the tab bar');
    await tester.pumpWidget(const SizedBox());
  });
}

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/app_version.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/home_screen.dart';
import 'package:remote_cl/ui/inspector.dart';
import 'package:remote_cl/ui/settings_screen.dart';
import 'package:remote_cl/ui/split_layout.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/theme_editor.dart';
import 'package:remote_cl/ui/themes.dart';
import 'package:remote_cl/ui/widgets.dart' show debugIsDesktop;
import 'package:xterm/xterm.dart';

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
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  List<Map<String, dynamic>> deviceRecords = [];
  String? revoked;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'device.list') return deviceRecords;
    if (method == 'device.revoke') {
      revoked = (params as Map)['id'] as String;
      deviceRecords = deviceRecords.where((d) => d['id'] != revoked).toList();
    }
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

List<String> _hexes(Palette p) => [
  for (final c in [
    p.bg, p.panel, p.panel2, p.border, p.code, p.text, p.muted, p.idle, p.accent, p.onAccent, p.accentSoft, //
    p.accentLine, p.green, p.red, p.redSoft, p.amber, p.amberSoft, p.amberLine, p.addBg, p.delBg, p.select, p.hover,
  ])
    colorHex(c),
];

void main() {
  test('the built-in themes are whole, and the Halyard ones are the palettes as they were', () {
    expect(_hexes(builtInThemes.first.palette), _hexes(Palette.dark));
    expect(_hexes(builtInThemes[1].palette), _hexes(Palette.light));
    expect(builtInThemes.map((t) => t.id).toSet(), hasLength(builtInThemes.length));
    for (final t in builtInThemes) {
      expect(t.ui.keys, containsAll(uiColorKeys), reason: t.name);
      expect(t.term.keys, containsAll(termColorKeys), reason: t.name);
      final back = AppTheme.fromJson(t.toJson());
      expect(_hexes(back.palette), _hexes(t.palette), reason: t.name);
      expect(back.terminal.brightCyan, t.terminal.brightCyan);
      expect(back.brightness, t.brightness);
    }
    final sol = builtInThemes.firstWhere((t) => t.id == 'solarized-dark');
    expect(sol.palette.bg, const Color(0xFF002B36));
    expect(sol.terminal.background, const Color(0xFF002B36));
    // Colors a theme leaves out are worked out from the ones it names.
    expect(sol.palette.accentSoft, const Color(0xFF268BD2).withAlpha(0x24));
    // Orca's: its app's neutral greys, its default terminal themes, the
    // selected fill it names itself; hover is the app's translucent one.
    final orca = builtInThemes.firstWhere((t) => t.id == 'orca-dark');
    expect(orca.palette.bg, const Color(0xFF0A0A0A));
    expect(orca.palette.select, const Color(0xFF353535));
    expect(orca.palette.hover, const Color(0xFFFAFAFA).withAlpha(0x12));
    expect(orca.terminal.background, const Color(0xFF282C34));
    final orcaLight = builtInThemes.firstWhere((t) => t.id == 'orca-light');
    expect(orcaLight.brightness, Brightness.light);
    expect(orcaLight.terminal.background, const Color(0xFFFFFFFF));
  });

  test('a theme from JSON needs a name and every color, written as hex', () {
    final good = builtInThemes[2].toJson();
    expect(AppTheme.fromJson({...good, 'id': null}).id, startsWith('custom-'));
    expect(() => AppTheme.fromJson({...good, 'name': ' '}), throwsFormatException);
    expect(
      () => AppTheme.fromJson({
        ...good,
        'ui': {...good['ui'] as Map}..remove('accent'),
      }),
      throwsFormatException,
    );
    expect(() => AppTheme.fromJson({...good, 'terminal': 'x'}), throwsFormatException);
    expect(
      () => AppTheme.fromJson({
        ...good,
        'ui': {...good['ui'] as Map, 'bg': 'blue'},
      }),
      throwsFormatException,
    );
    expect(parseHex('#abc'), const Color(0xFFAABBCC));
    expect(parseHex('80FF0000'), const Color(0x80FF0000));
    expect(colorHex(const Color(0x80FF0000)), '#80FF0000');
    expect(colorHex(const Color(0xFF0A0B0C)), '#0A0B0C');
  });

  test('the default file editor is saved on this device', () async {
    final storage = AppStorage(_Mem());
    final key = await DhKeyPair.generate();
    final app = await AppState.forTest(storage, key);
    expect(app.fileEditor, FileEditor.preview);
    app.setFileEditor(FileEditor.vscode);
    expect((await AppState.forTest(storage, key)).fileEditor, FileEditor.vscode);
  });

  test('choosing, saving and deleting themes, and the terminal font, last across launches', () async {
    final kv = _Mem();
    final key = await DhKeyPair.generate();
    final app = await AppState.forTest(AppStorage(kv), key);
    expect(app.darkTheme.id, 'halyard-dark');
    expect(app.themeMode, ThemeMode.dark);

    // A light theme shows light mode; a dark one goes back.
    await app.useTheme(builtInThemes.firstWhere((t) => t.id == 'github-light'));
    expect(app.themeMode, ThemeMode.light);
    expect(app.lightTheme.id, 'github-light');
    final custom = builtInThemes.firstWhere((t) => t.id == 'dracula').copyWith(id: 'custom-1', name: 'Mine');
    await app.saveTheme(custom);
    await app.useTheme(custom);
    expect(app.themeMode, ThemeMode.dark);
    expect(app.darkTheme.name, 'Mine');

    // Following the system, choosing only sets the theme for its side.
    await app.setThemeMode(ThemeMode.system);
    await app.useTheme(builtInThemes.firstWhere((t) => t.id == 'solarized-light'));
    expect(app.themeMode, ThemeMode.system);
    app.setTerminalPrefs(const TerminalPrefs(fontFamily: 'Menlo', fontSize: 16, cursor: TerminalCursorType.underline));

    final again = await AppState.forTest(AppStorage(kv), key);
    expect(again.themeMode, ThemeMode.system);
    expect(again.darkTheme.name, 'Mine');
    expect(again.lightTheme.id, 'solarized-light');
    expect(again.terminalPrefs.fontFamily, 'Menlo');
    expect(again.terminalPrefs.fontSize, 16);
    expect(again.terminalPrefs.cursor, TerminalCursorType.underline);
    expect(again.terminalThemeId, isNull);
    await again.setTerminalTheme('dracula');
    expect((await AppState.forTest(AppStorage(kv), key)).terminalThemeId, 'dracula');

    // A deleted theme in use gives way to the built-in one.
    await again.deleteTheme(again.darkTheme);
    expect(again.darkTheme.id, 'halyard-dark');
    expect((await AppState.forTest(AppStorage(kv), key)).customThemes, isEmpty);

    expect(
      TerminalPrefs.fromJson({'fontSize': 99, 'lineHeight': 0.1, 'cursor': 'nope'}).fontSize,
      TerminalPrefs.maxSize,
    );
  });

  Future<(AppState, Widget)> settings(WidgetTester tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final conn = _Conn(key);
    await tester.binding.setSurfaceSize(const Size(1100, 900));
    return (
      app,
      AppScope(
        state: app,
        child: ListenableBuilder(
          listenable: app,
          builder: (context, _) => MaterialApp(
            theme: buildTheme(Brightness.light, palette: app.lightTheme.palette),
            darkTheme: buildTheme(Brightness.dark, palette: app.darkTheme.palette),
            themeMode: app.themeMode,
            home: SettingsScreen(conn: conn),
          ),
        ),
      ),
    );
  }

  testWidgets('settings list categories on the left; a theme card is chosen with a tap', (tester) async {
    final (app, w) = await settings(tester);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    for (final c in ['화면', '터미널', '이 서버', '이 기기', '서버 목록']) {
      expect(find.text(c), findsWidgets);
    }
    expect(find.byType(ThemeCard), findsNWidgets(builtInThemes.length));

    await tester.tap(find.byTooltip('Dracula 쓰기'));
    await tester.pumpAndSettle();
    expect(app.darkTheme.id, 'dracula');
    expect(Theme.of(tester.element(find.byType(SettingsScreen))).extension<Palette>()!.bg, const Color(0xFF282A36));

    await tester.tap(find.text('터미널').first);
    await tester.pumpAndSettle();
    expect(find.byType(TerminalSettings), findsOneWidget);
    expect(find.byType(ThemeCard), findsNothing);
    final preview = tester.widget<TerminalView>(find.byType(TerminalView));
    expect(preview.theme.background, const Color(0xFF282A36), reason: 'the terminal follows the theme');
    await tester.tap(find.text('밑줄'));
    await tester.pumpAndSettle();
    expect(app.terminalPrefs.cursor, TerminalCursorType.underline);
  });

  testWidgets('phone settings show the version of the app', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    PackageInfo.setMockInitialValues(
      appName: 'Halyard',
      packageName: 'halyard',
      version: '0.8.48',
      buildNumber: '848',
      buildSignature: '',
    );
    await AppVersion.load();
    addTearDown(() => AppVersion.text = '');
    final (_, w) = await settings(tester);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('정보'), 200);
    expect(find.text('Halyard 0.8.48 (848)'), findsOneWidget);
    await tester.tap(find.text('정보'));
    await tester.pumpAndSettle();
    expect(find.text('0.8.48 (848)'), findsOneWidget);
    expect(find.text('Sailboat'), findsOneWidget);
  });

  testWidgets('phone settings resize the app immediately and save the chosen scale', (tester) async {
    debugIsDesktop = false;
    addTearDown(() => debugIsDesktop = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 844);
    addTearDown(tester.view.reset);
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final storage = AppStorage(_Mem());
    final app = (await tester.runAsync(() => AppState.forTest(storage, key)))!;
    final conn = _Conn(key);
    await tester.pumpWidget(AppScope(
      state: app,
      child: ListenableBuilder(
        listenable: app,
        builder: (context, _) => MaterialApp(
          theme: buildTheme(Brightness.dark),
          builder: (context, child) => Zoom(zoom: app.zoom, child: child!),
          home: SettingsScreen(conn: conn),
        ),
      ),
    ));
    await tester.tap(find.text('화면'));
    await tester.pumpAndSettle();
    final chooser = find.byType(DropdownButton<double>);
    Future<void> choose(String label) async {
      await tester.tap(chooser);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    await choose('75%');
    expect(app.zoom, 0.75);
    final dropdown = tester.widget<DropdownButton<double>>(chooser);
    expect(dropdown.focusNode!.hasFocus, isFalse);
    expect(dropdown.style!.fontWeight, FontWeight.normal);
    expect(MediaQuery.sizeOf(tester.element(chooser)).width, closeTo(320 / 0.75, 0.01));
    expect((await tester.runAsync(() => AppState.forTest(storage, key)))!.zoom, 0.75);

    await choose('125%');
    expect(MediaQuery.sizeOf(tester.element(chooser)).width, 256);
    await choose('100% (기본)');
    expect(app.zoom, 1);
    expect(MediaQuery.sizeOf(tester.element(chooser)).width, 320);
    expect(tester.takeException(), isNull);
  });

  testWidgets('on a phone, settings are a list of categories, each opening on its own', (tester) async {
    final (app, w) = await settings(tester);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    for (final c in ['화면', '터미널', '이 서버', '이 기기', '서버 목록']) {
      expect(find.text(c), findsOneWidget, reason: c);
    }
    expect(find.byType(ThemeCard), findsNothing, reason: 'only the list');
    await tester.tap(find.text('화면'));
    await tester.pumpAndSettle();
    expect(find.byType(ThemeCard), findsWidgets);
    expect(find.text('서버 목록'), findsNothing);
    // Back: to the list, not out of settings.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.text('서버 목록'), findsOneWidget);
    expect(find.byType(ThemeCard), findsNothing);
  });

  testWidgets('a new theme starts from the current one and is saved with the colors picked', (tester) async {
    final (app, w) = await settings(tester);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    await tester.tap(find.text('새 테마'));
    await tester.pumpAndSettle();
    expect(find.byType(ThemeEditor), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '이름'), '내 테마');

    await tester.tap(find.text('강조색'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'HEX (#RRGGBB, #AARRGGBB)'), '#FF0000');
    await tester.tap(find.text('확인'));
    await tester.pumpAndSettle();
    expect(find.text('#FF0000'), findsOneWidget);

    await tester.tap(find.text('저장하고 쓰기'));
    await tester.pumpAndSettle();
    expect(find.byType(ThemeEditor), findsNothing);
    expect(app.customThemes.single.name, '내 테마');
    expect(app.customThemes.single.ui['accent'], const Color(0xFFFF0000));
    expect(app.customThemes.single.ui['bg'], Palette.dark.bg, reason: 'copied from the theme in use');
    expect(app.darkTheme.name, '내 테마');
  });

  testWidgets('the terminal can take another theme\'s colors than the app\'s', (tester) async {
    final (app, w) = await settings(tester);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    await tester.tap(find.text('터미널').first);
    await tester.pumpAndSettle();
    TerminalView view() => tester.widget<TerminalView>(find.byType(TerminalView));
    expect(view().theme.background, app.darkTheme.terminal.background);

    await tester.tap(find.byKey(const ValueKey('term-dracula')));
    await tester.pumpAndSettle();
    expect(app.terminalThemeId, 'dracula');
    expect(app.darkTheme.id, 'halyard-dark', reason: 'the app keeps its theme');
    expect(view().theme.background, const Color(0xFF282A36));
    expect(app.terminalFor(Brightness.light).background, const Color(0xFF282A36));

    await tester.tap(find.byKey(const ValueKey('term-follow')));
    await tester.pumpAndSettle();
    expect(app.terminalThemeId, isNull);
    expect(view().theme.background, app.darkTheme.terminal.background);
  });

  testWidgets('the session terminal draws in the theme and the chosen font', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    await app.useTheme(builtInThemes.firstWhere((t) => t.id == 'nord'));
    app.setTerminalPrefs(const TerminalPrefs(fontFamily: 'Menlo', fontSize: 18, lineHeight: 1.4));
    final conn = _Conn(key);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark, palette: app.darkTheme.palette),
          home: Scaffold(body: TerminalPanel(ctl: conn.controller('s'))),
        ),
      ),
    );
    await tester.pump();
    final v = tester.widget<TerminalView>(find.byType(TerminalView));
    expect(v.theme.background, const Color(0xFF2E3440));
    expect(v.textStyle.fontFamily, 'Menlo');
    expect(v.textStyle.fontSize, 18);
    expect(v.textStyle.height, 1.4);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the selected tab reaches the bottom of its bar, into the session', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final conn = _Conn(key);
    for (final id in ['a', 'b']) {
      conn.sessions[id] = SessionInfo.fromJson({'id': id, 'state': 'idle', 'title': 'tab $id'});
    }
    conn.layout = PaneLayout()
      ..open('a')
      ..open('b');
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: HomeScreen(conn: conn),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    final tab = tester.getRect(find.ancestor(of: find.text('tab b'), matching: find.byType(Material)).first);
    final bar = tester.getRect(find.ancestor(of: find.text('tab b'), matching: find.byType(ListView)).first);
    expect(tab.bottom, bar.bottom);
    expect(tab.top, bar.top + 4);
    await tester.pumpWidget(const SizedBox());
  });

  test('a server keeps its alias across launches, and shows it instead of its own name', () async {
    final p = ServerProfile(serverId: 'x', name: 'WIN-13R5HOLR39J', url: 'https://a', serverKey: Uint8List(32));
    expect(p.label, 'WIN-13R5HOLR39J');
    expect(p.aliased, isNull);
    final kv = _Mem();
    final key = await DhKeyPair.generate();
    final app = await AppState.forTest(AppStorage(kv), key);
    app.servers.add(p);
    await app.setAlias(p, '  windev  ');
    expect(p.label, 'windev');
    expect(p.aliased, 'WIN-13R5HOLR39J');
    final back = (await AppStorage(kv).servers()).single;
    expect(back.alias, 'windev');
    expect(back.label, 'windev');
    await app.setAlias(back, '');
    expect(back.alias, isNull);
    expect(back.label, 'WIN-13R5HOLR39J');
  });

  testWidgets('server settings refresh live device status and revoke a selected device', (tester) async {
    final (_, w) = await settings(tester);
    await tester.pumpWidget(w);
    final conn = tester.widget<SettingsScreen>(find.byType(SettingsScreen)).conn as _Conn;
    conn.status = LinkStatus.connected;
    conn.deviceRecords = [
      {'id': 'phone', 'name': 'Phone', 'connected': false},
      {'id': 'desktop', 'name': 'Desktop', 'connected': true, 'current': true},
    ];
    await tester.tap(find.text('이 서버').first);
    await tester.pumpAndSettle();
    expect(find.text('접속 중 1대'), findsOneWidget);
    expect(find.text('오프라인'), findsOneWidget);
    conn.deviceRecords.first['connected'] = true;
    conn.deviceListRevision++;
    conn.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('접속 중 2대'), findsOneWidget);
    await tester.tap(find.byTooltip('Phone 연결 해제'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('연결 해제'));
    await tester.pumpAndSettle();
    expect(conn.revoked, 'phone');
    expect(find.text('Phone'), findsNothing);
    expect(find.text('Desktop (이 기기)'), findsOneWidget);
    expect(find.text('접속 중 1대'), findsOneWidget);
  });

  testWidgets('settings name the server on this device', (tester) async {
    final (app, w) = await settings(tester);
    await tester.pumpWidget(w);
    await tester.pumpAndSettle();
    final c = tester.widget<SettingsScreen>(find.byType(SettingsScreen)).conn;
    app.servers.add(c.profile);
    await tester.tap(find.text('이 서버').first);
    await tester.pumpAndSettle();
    expect(find.text('없음 · 이 기기에서만 쓰는 이름입니다'), findsOneWidget);
    await tester.tap(find.text('별칭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'windev');
    await tester.tap(find.text('확인'));
    await tester.pumpAndSettle();
    expect(c.profile.alias, 'windev');
    expect(find.text('windev'), findsWidgets);
  });

  testWidgets('the sidebar toggle is at the left, the inspector one at the right, and headers fold to a line', (
    tester,
  ) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final conn = _Conn(key);
    conn.sessions['a'] = SessionInfo.fromJson({'id': 'a', 'state': 'idle', 'title': 'Fix the bug', 'cwd': '/w/app'});
    conn.layout = PaneLayout()..open('a');
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: HomeScreen(conn: conn),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    final left = tester.getCenter(find.byTooltip('사이드바 숨기기 (Ctrl+B)'));
    final right = tester.getCenter(find.byTooltip('정보 패널 숨기기 (Ctrl+I)'));
    expect(left.dx, lessThan(200));
    expect(right.dx, greaterThan(1100));
    expect(find.byTooltip('정보 패널 보기'), findsNothing, reason: 'no longer in each session header');

    expect(find.textContaining('/w/app'), findsOneWidget);
    await tester.tap(find.byTooltip('헤더 간단히'));
    await tester.pump();
    expect(app.compactHeader, isTrue);
    expect(find.textContaining('/w/app'), findsNothing);
    await tester.tap(find.byTooltip('헤더 자세히'));
    await tester.pump();
    expect(find.textContaining('/w/app'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the inspector shows, narrower, when the sidebar and it were made wide', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final conn = _Conn(key);
    conn.sessions['a'] = SessionInfo.fromJson({'id': 'a', 'state': 'idle', 'title': 'Fix the bug', 'cwd': '/w/app'});
    conn.layout = PaneLayout()..open('a');
    // Both made wide: 520 + 640 beside a 1300 window left no 620px for the
    // session, and the inspector's button showed nothing.
    app.setPaneWidths(sidebar: 520, inspector: 640);
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: HomeScreen(conn: conn),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    final inspector = find.byType(Inspector);
    expect(inspector, findsOneWidget);
    final w = tester.getSize(inspector).width;
    expect(w, lessThan(640), reason: 'it gives way');
    expect(w, greaterThanOrEqualTo(220));
    expect(app.inspectorWidth, 640, reason: 'the width it was made is kept for a wider window');
    // A wider window shows it at the width it was made.
    await tester.binding.setSurfaceSize(const Size(1900, 800));
    await tester.pump();
    expect(tester.getSize(inspector).width, 640);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the sidebar edge follows the pointer, folds the sidebar past the left, and brings it back', (
    tester,
  ) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final conn = _Conn(key);
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: HomeScreen(conn: conn),
        ),
      ),
    );
    await tester.pump();
    final edge = find.byType(PaneResizer).first;
    final start = tester.getCenter(edge);
    final g = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await g.moveTo(start + const Offset(30, 0)); // past the drag slop
    await tester.pump();
    await g.moveTo(Offset(350, start.dy));
    await tester.pump();
    expect(app.sidebarWidth, closeTo(350, 1), reason: 'the width is where the pointer is');

    await g.moveTo(Offset(60, start.dy));
    await tester.pump();
    expect(find.byTooltip('사이드바 숨기기 (Ctrl+B)'), findsOneWidget, reason: 'not closed while still held');
    expect(tester.getCenter(find.byType(PaneResizer).first).dx, lessThan(20), reason: 'folded away');

    await g.moveTo(Offset(300, start.dy));
    await tester.pump();
    expect(app.sidebarWidth, closeTo(300, 1));
    expect(tester.getCenter(find.byType(PaneResizer).first).dx, closeTo(302, 4));

    await g.moveTo(Offset(40, start.dy));
    await tester.pump();
    await g.up();
    await tester.pump();
    expect(find.byTooltip('사이드바 보기 (Ctrl+B)'), findsOneWidget, reason: 'let go folded: closed');
    expect(app.sidebarWidth, closeTo(300, 1), reason: 'opens again at its last width');
    await tester.pump(const Duration(seconds: 1)); // the edge's double-click timer
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('switching servers and back keeps the panels, folded projects and open terminals', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    final a = _Conn(key), b = _Conn(key);
    for (final c in [a, b]) {
      c.projects = [
        Project.fromJson({'id': 'p', 'name': 'proj', 'path': '/p'}),
      ];
      c.sessions['s'] = SessionInfo.fromJson({'id': 's', 'projectId': 'p', 'state': 'idle', 'title': 'a session'});
    }
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    Future<void> show(ServerConn c) async {
      await tester.pumpWidget(
        AppScope(
          state: app,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: HomeScreen(key: ValueKey(c), conn: c),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 2)); // tooltips from the last taps go away
    }

    await show(a);
    expect(find.text('a session'), findsOneWidget);
    await tester.tap(find.text('proj')); // fold the project
    await tester.pump();
    expect(find.text('a session'), findsNothing);

    await show(b);
    expect(find.text('a session'), findsOneWidget, reason: 'the other server has its own');
    await tester.tap(find.byTooltip('사이드바 숨기기 (Ctrl+B)'));
    await tester.pump();

    await show(a);
    expect(find.byTooltip('사이드바 보기 (Ctrl+B)'), findsOneWidget, reason: 'the window keeps its sidebar hidden');
    await tester.tap(find.byTooltip('사이드바 보기 (Ctrl+B)'));
    await tester.pump();
    expect(find.text('proj'), findsOneWidget);
    expect(find.text('a session'), findsNothing, reason: 'still folded');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
  });
}

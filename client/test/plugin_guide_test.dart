import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/downloads.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/plugin_guide.dart';
import 'package:remote_cl/ui/settings_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Memory implements KeyValueStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 'Server', url: '', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 'test',
        onProfileChanged: () async {},
      );
  final writes = <Map>[];
  bool conflict = false;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'fs.list') {
      final home = const {'~', '/home'}.contains((params as Map)['path']);
      return {
        'path': home ? '/home' : '/home/code',
        if (!home) 'parent': '/home',
        'entries': [
          if (home) {'name': 'code', 'dir': true},
        ],
      };
    }
    if (method == 'fs.write') {
      writes.add(params as Map);
      if (conflict) throw RpcException('conflict', 'exists');
      return {};
    }
    throw StateError('unexpected request $method');
  }
}

Future<(_Conn, String)> _open(WidgetTester tester, {bool phone = false, bool connected = false}) async {
  debugIsDesktop = !phone;
  addTearDown(() => debugIsDesktop = null);
  final size = phone ? const Size(360, 740) : const Size(1080, 800);
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Memory()), key)))!;
  final conn = _Conn(key)..status = connected ? LinkStatus.connected : LinkStatus.offline;
  final source = (await tester.runAsync(() => rootBundle.loadString(PluginGuide.asset)))!;
  await tester.pumpWidget(
    AppScope(
      state: app,
      child: MaterialApp(
        theme: buildTheme(phone ? Brightness.light : Brightness.dark),
        home: SettingsScreen(conn: conn),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('플러그인').first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('플러그인 제작 가이드'));
  await tester.pump();
  await tester.runAsync(() => rootBundle.loadString(PluginGuide.asset));
  await tester.pumpAndSettle();
  expect(find.byType(PluginGuide), findsOneWidget);
  return (conn, source);
}

void main() {
  testWidgets('guide available without plugins, copy and device save use the whole bundled document', (tester) async {
    final (_, source) = await _open(tester);
    expect(source, contains('HALYARD_PLUGIN_GUIDE.md'));
    final headings = RegExp(r'^## (.+)$', multiLine: true).allMatches(source).map((m) => m[1]!.trim());
    for (final title in headings) {
      await tester.tap(find.text(title).first);
      await tester.pumpAndSettle();
      expect(find.textContaining(title, findRichText: true), findsWidgets);
    }
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text('AI용 복사'));
    await tester.pumpAndSettle();
    expect(clipboard, source);
    final original = Downloads.save;
    addTearDown(() => Downloads.save = original);
    String? saved;
    Downloads.save = (name, bytes) async {
      expect(name, 'HALYARD_PLUGIN_GUIDE.md');
      saved = utf8.decode(bytes);
      return SavedDownload(name);
    };
    await tester.tap(find.text('기기에 저장'));
    await tester.pumpAndSettle();
    expect(saved, source);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '서버에 저장')).onPressed, isNull);
  });

  testWidgets('phone can read examples and select a folder to export without overwriting', (tester) async {
    final (conn, source) = await _open(tester, phone: true, connected: true);
    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('서버 작업 예제').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('hello-tools/plugin.json', findRichText: true), findsWidgets);
    await tester.tap(find.text('서버에 저장'));
    await tester.pumpAndSettle();
    expect(conn.writes, isEmpty);
    await tester.tap(find.text('code'));
    await tester.pumpAndSettle();
    conn.conflict = true;
    await tester.tap(find.text('여기에 저장'));
    await tester.pumpAndSettle();
    expect(find.text('여기에 저장'), findsOneWidget);
    expect(conn.writes.single['overwrite'], false);
    expect(find.textContaining('같은 이름의 파일'), findsOneWidget);
    conn.conflict = false;
    await tester.tap(find.byTooltip('상위 폴더'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('여기에 저장'));
    await tester.pumpAndSettle();
    expect(find.text('여기에 저장'), findsNothing);
    expect(conn.writes.map((v) => v['path']), ['/home/code/HALYARD_PLUGIN_GUIDE.md', '/home/HALYARD_PLUGIN_GUIDE.md']);
    expect(utf8.decode(base64Decode(conn.writes.last['data'] as String)), source);
    expect(conn.writes.last['overwrite'], false);
  });
}

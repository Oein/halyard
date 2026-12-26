import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/plugin_view.dart';
import 'package:remote_cl/ui/theme.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  Object? request;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    switch (method) {
      case 'github.status':
        return {'loggedIn': false};
      case 'plugin.call':
        request = params;
        return {
          'children': [
            {'type': 'text', 'text': 'Result'},
          ],
        };
      case 'fs.list':
        return {
          'path': '/Pjs',
          'entries': [
            {'name': 'a', 'dir': true},
            {'name': 'b', 'dir': true},
          ],
        };
      case 'project.add':
        return {'id': 'new', 'name': 'a', 'path': (params as Map)['path']};
    }
    return {};
  }
}

void main() {
  const plugin = <String, dynamic>{
    'id': 'test',
    'digest': 'v1',
    'actions': ['query'],
    'views': [
      {
        'target': 'project.create.folder',
        'title': 'Personal',
        'children': [
          {'type': 'projects', 'path': '~/Pjs'},
        ],
      },
      {
        'target': 'project.create.tabs',
        'title': 'Work',
        'children': [
          {'type': 'text', 'text': 'More'},
        ],
      },
      {
        'target': 'sidebar',
        'title': 'Tools',
        'children': [
          {'type': 'input', 'key': 'name', 'label': 'Name'},
          {'type': 'button', 'title': 'Send', 'action': 'query'},
        ],
      },
    ],
  };

  testWidgets('sidebar view is opt-in and sends form only on explicit action', (tester) async {
    final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!)..plugins = [plugin];
    expect(PluginView.at(conn, 'sidebar'), isEmpty);
    await conn.setPluginEnabled(plugin, true);
    final view = PluginView.at(conn, 'sidebar').single;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(body: Builder(builder: (context) => view.sidebarTile(context, conn))),
      ),
    );
    await tester.tap(find.text('Tools'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'alpha');
    expect(conn.request, isNull);
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(conn.request, {
      'id': 'test',
      'digest': 'v1',
      'action': 'query',
      'input': {'name': 'alpha'},
    });
    expect(find.text('Result'), findsOneWidget);
    await conn.setPluginEnabled(plugin, false);
    await tester.pumpAndSettle();
    expect(find.text('Send'), findsNothing);
    expect(find.text('비활성화된 플러그인입니다.'), findsOneWidget);
    expect(PluginView.at(conn, 'sidebar'), isEmpty);
  });

  testWidgets('project replacement preserves built-in tab and returns selected folder', (tester) async {
    final conn = _Conn((await tester.runAsync(DhKeyPair.generate))!)..plugins = [plugin];
    await conn.setPluginEnabled(plugin, true);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()));
    final result = showAddProjectDialog(nav.currentContext!, conn);
    await tester.pumpAndSettle();
    expect(find.text('Work'), findsOneWidget);
    expect(find.text('서버 폴더 (기본)'), findsOneWidget);
    await tester.tap(find.text('Personal'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.pumpAndSettle();
    expect(find.text('b'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, 'a'));
    await tester.pumpAndSettle();
    expect((await result)?.project.path, '/Pjs/a');
  });
}

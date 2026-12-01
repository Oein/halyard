// An archived session row in a narrow desktop sidebar (200-264px, the drag range starts at 200):
// a long project subtitle, bypass, a worktree and the unarchive button must fit without overflow.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/sidebar.dart';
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
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      method.endsWith('.list') ? const [] : <String, dynamic>{};
}

final _long = 'very-long-project-name-' * 6;

void main() {
  late AppState state;

  Future<_Conn> conn(WidgetTester tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    return _Conn(key);
  }

  void session(
    ServerConn c,
    String id,
    String? project, {
    String state = 'exited',
    bool archived = false,
    bool bypass = false,
    String? worktree,
    String? title,
    int minutesAgo = 0,
  }) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': title ?? id,
      'state': state,
      if (project != null) 'projectId': project else 'scratch': true,
      'archived': archived,
      if (bypass) 'permissionMode': 'bypassPermissions',
      'worktree': ?worktree,
      'branch': ?worktree,
      'lastActiveAt': DateTime.now().subtract(Duration(minutes: minutesAgo)).toUtc().toIso8601String(),
    });
  }

  Widget app(ServerConn c, double width, {EdgeInsets insets = EdgeInsets.zero}) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: insets),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: Sidebar(
                  conn: c,
                  selected: null,
                  onOpen: (_) {},
                  onNewSession: (_) {},
                  onNewScratch: () {},
                  onAddProject: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  List<String> collect() {
    final errors = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (d) {
      final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(2).join(' | ').trim();
      errors.add('${d.exceptionAsString().split('\n').first} @ $where');
    };
    addTearDown(() => FlutterError.onError = old);
    return errors;
  }

  for (final w in [200.0, 230.0, 264.0]) {
    testWidgets('archived row with long subtitle, bypass, worktree at ${w}px: no overflow, unarchive visible', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1000, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      c.projects = [
        Project.fromJson({'id': 'p', 'name': _long, 'path': '/w/p'}),
      ];
      session(
        c,
        'arch',
        'p',
        archived: true,
        bypass: true,
        worktree: 'feature/x',
        title: _long,
        minutesAgo: 60 * 24 * 30,
      );
      c.memory['sidebar.archived'] = true;
      c.memory['sidebar.open'] = <String, bool>{'p': false};
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      late final int rows, btns;
      Rect? rowRect, btnRect;
      try {
        await tester.pumpWidget(app(c, w));
        await tester.pump();
        final row = find.byType(SessionRow);
        final btn = find.descendant(of: row, matching: find.byIcon(Icons.unarchive_outlined));
        rows = row.evaluate().length;
        btns = btn.evaluate().length;
        if (rows == 1 && btns == 1) {
          rowRect = tester.getRect(row);
          btnRect = tester.getRect(btn);
        }
        await tester.pumpWidget(const SizedBox());
      } finally {
        FlutterError.onError = old;
      }
      expect(rows, 1);
      expect(btns, 1);
      // ignore: avoid_print
      print('${w}px: row $rowRect, unarchive $btnRect, errors $errors');
      final overflow = errors.where((e) => e.contains('overflowed')).toList();
      expect(overflow, isEmpty, reason: 'RenderFlex overflow at ${w}px');
      expect(btnRect!.right, lessThanOrEqualTo(rowRect!.right + 0.5), reason: 'unarchive button clipped at ${w}px');
    });
  }
}

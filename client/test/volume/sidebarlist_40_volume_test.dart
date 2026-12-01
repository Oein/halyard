// Large volumes in the sidebar: many projects and sessions, long names,
// narrow widths, phone with the keyboard up.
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

void main() {
  late AppState state;

  Future<_Conn> conn(WidgetTester tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    return _Conn(key);
  }

  void session(ServerConn c, String id, String project, String st) {
    c.sessions[id] = SessionInfo.fromJson({
      'id': id,
      'title': id,
      'state': st,
      'projectId': project,
      'lastActiveAt': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Widget app(ServerConn c, double width) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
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
  );

  for (final (size, n) in [(const Size(1000, 640), 12), (const Size(1280, 800), 40), (const Size(1000, 640), 40)]) {
    testWidgets('$n waiting sessions on ${size.width.toInt()}x${size.height.toInt()}: the project tree stays in view', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      c.projects = [
        for (var i = 0; i < 4; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < n; i++) {
        session(c, 'wait$i', 'p${i % 4}', 'waiting');
      }
      await tester.pumpWidget(app(c, 264));
      await tester.pump();
      final rows = find.textContaining('허용 요청');
      final label = find.text('프로젝트');
      // The first project row: the most recently active project comes first.
      final firstProject = find.textContaining(RegExp(r'^project \d+$'));
      final bottom = size.height;
      final labelTop = label.evaluate().isEmpty ? double.infinity : tester.getTopLeft(label).dy;
      final projTop = firstProject.evaluate().isEmpty ? double.infinity : tester.getTopLeft(firstProject.first).dy;
      // ignore: avoid_print
      print(
        '$n waiting @ $size: needs-you rows on screen ${rows.evaluate().length}, '
        '"프로젝트" label y=$labelTop, first project row y=$projTop, viewport bottom $bottom, '
        '"더 보기" ${find.textContaining('더 보기').evaluate().length}',
      );
      expect(labelTop, lessThan(bottom), reason: 'the project tree is pushed below the fold by the waiting list');
      expect(projTop, lessThan(bottom), reason: 'no project row is on screen');
    });
  }
}

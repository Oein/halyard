// 응답 필요 section with many waiting sessions: it should fold into "N개 더 보기"
// rather than pushing the project tree off screen.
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

  Widget app(ServerConn c, double width, double keyboard) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: EdgeInsets.only(bottom: keyboard)),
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

  for (final (name, size, width, keyboard) in [
    ('phone + keyboard', const Size(390, 844), 300.0, 336.0),
    ('phone', const Size(390, 844), 300.0, 0.0),
    ('tablet', const Size(820, 1180), 280.0, 0.0),
    ('desktop', const Size(1280, 800), 264.0, 0.0),
    ('small desktop', const Size(1000, 640), 264.0, 0.0),
  ]) {
    testWidgets('40 waiting sessions on $name: the waiting section is clamped and projects stay reachable', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      c.projects = [
        for (var i = 0; i < 4; i++) Project.fromJson({'id': 'p$i', 'name': 'project $i', 'path': '/w/p$i'}),
      ];
      for (var i = 0; i < 40; i++) {
        session(c, 'wait$i', 'p${i % 4}', 'waiting');
      }
      await tester.pumpWidget(app(c, width, keyboard));
      await tester.pump();
      expect(tester.takeException(), isNull);

      final visibleBottom = size.height - keyboard;
      // The section's extent: from its label to the last waiting card built.
      final label = find.textContaining('응답 필요 ·');
      final cards = find.textContaining('허용 요청');
      final labelTop = tester.getTopLeft(label).dy;
      final lastCardBottom = tester.getBottomLeft(cards.last).dy;
      final projectsLabel = find.text('프로젝트');
      final projTop = projectsLabel.evaluate().isEmpty ? double.infinity : tester.getTopLeft(projectsLabel).dy;
      // ignore: avoid_print
      print(
        '$name: cards built ${cards.evaluate().length}, section ${labelTop.toInt()}..${lastCardBottom.toInt()}, '
        '"프로젝트" y=$projTop, visible bottom $visibleBottom, 더 보기 ${find.textContaining('더 보기').evaluate().length}',
      );
      expect(
        cards.evaluate().length,
        lessThanOrEqualTo(6),
        reason: 'all waiting cards are listed; the section is not clamped',
      );
      expect(find.textContaining('더 보기'), findsWidgets, reason: 'no "N개 더 보기" fold for the extra waiting sessions');
      expect(projTop, lessThan(visibleBottom), reason: 'the 프로젝트 section is pushed below the visible area');
    });
  }
}

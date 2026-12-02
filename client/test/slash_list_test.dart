import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';


class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  int skillLookups = 0;
  int sends = 0;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'session.input') sends++;
    if (method == 'session.skills') {
      skillLookups++;
      return [
        {'name': 'openai-docs', 'description': 'API 문서', 'source': 'system'},
        {'name': 'build-check', 'description': '프로젝트 빌드 확인', 'source': 'project'},
      ];
    }
    if (method == 'session.commands') {
      return [
        {'name': 'model', 'description': '모델을 보거나 바꿉니다', 'terminal': true},
        {'name': 'compact', 'description': '대화를 줄입니다', 'idleOnly': true},
      ];
    }
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

void main() {
  testWidgets('Codex completes a skill at the cursor without submitting the draft', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    final ctl = conn.controller('skills');
    ctl.updateInfo(SessionInfo.fromJson({'id': 'skills', 'state': 'idle', 'agent': 'codex', 'chat': true}));
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: SessionView(conn: conn, sessionId: 'skills', embedded: true)),
    ));
    final field = find.byType(TextField).last;
    await tester.tap(field);
    await tester.enterText(field, r'확인 $');
    await tester.pump();
    expect(find.text(r'$openai-docs'), findsOneWidget);
    expect(find.text(r'$build-check'), findsOneWidget);
    await tester.enterText(field, r'확인 $build');
    await tester.pump();
    expect(find.text(r'$openai-docs'), findsNothing);
    expect(find.text(r'$build-check'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, r'확인 $build-check ');
    expect(find.text(r'$build-check'), findsNothing);
    expect(conn.skillLookups, 1);
    expect(conn.sends, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the / list: opens at once, goes when the / does, again after an Esc, marks at the right', (
    tester,
  ) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    await tester.binding.setSurfaceSize(const Size(1000, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 's', embedded: true),
        ),
      ),
    );
    conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await tester.pump();
    final field = find.byType(TextField).last;
    await tester.tap(field);
    await tester.pump();
    await tester.enterText(field, '/');
    await tester.pump();
    await tester.pump();
    expect(find.text('/model'), findsOneWidget);
    // The terminal mark at the row's right end, whatever the name's length.
    final mark = tester.getRect(find.byTooltip('결과가 터미널에 표시됩니다'));
    final row = tester.getRect(find.ancestor(of: find.text('/model'), matching: find.byType(Row)).first);
    expect(row.right - mark.right, lessThan(20));

    await tester.enterText(field, '');
    await tester.pump();
    expect(find.text('/model'), findsNothing);

    // Esc closes it; emptied and typed again, it opens.
    await tester.enterText(field, '/');
    await tester.pump();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('/model'), findsNothing);
    await tester.enterText(field, '');
    await tester.pump();
    await tester.enterText(field, '/');
    await tester.pump();
    expect(find.text('/model'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the / list dims what the agent refuses while it works', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key);
    await tester.binding.setSurfaceSize(const Size(1000, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: SessionView(conn: conn, sessionId: 's', embedded: true),
        ),
      ),
    );
    conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await tester.pump();
    final field = find.byType(TextField).last;
    await tester.tap(field);
    await tester.pump();
    conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'working'}));
    await tester.pump();
    await tester.enterText(field, '/');
    await tester.pump();
    await tester.pump();
    double opacity(String name) =>
        tester.widget<Opacity>(find.ancestor(of: find.text(name), matching: find.byType(Opacity)).first).opacity;
    expect(find.text('작업 중에는 쓸 수 없습니다'), findsOneWidget);
    expect(find.text('대화를 줄입니다'), findsNothing);
    expect(opacity('/compact'), lessThan(1));
    expect(opacity('/model'), 1);

    // Idle: as any other.
    conn.controller('s').updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'idle'}));
    await tester.enterText(field, '');
    await tester.pump();
    await tester.enterText(field, '/');
    await tester.pump();
    await tester.pump();
    expect(find.text('작업 중에는 쓸 수 없습니다'), findsNothing);
    expect(find.text('대화를 줄입니다'), findsOneWidget);
    expect(opacity('/compact'), 1);
    await tester.pumpWidget(const SizedBox());
  });
}

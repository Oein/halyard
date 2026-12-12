import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/sailfile_dialog.dart';
import 'package:remote_cl/ui/theme.dart';

/// A server with two Sailfile templates, which keeps what is saved.
class _Server implements ServerConn {
  String? saved;
  String? refuse;

  @override
  Future<List<SailTemplate>> sailTemplates() async => [
    SailTemplate(id: 'base', name: '기본', description: '기본 도구', content: 'FROM debian:stable\n'),
    SailTemplate(id: 'node', name: 'Node.js', description: 'Node.js LTS', content: 'FROM node:lts\n'),
  ];

  @override
  Future<void> putSailfile(String projectId, String content) async {
    if (refuse != null) throw RpcException('bad_request', refuse!);
    saved = '$projectId:$content';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('the server and session say Docker mode', () {
    final info = ServerInfo.fromJson({'sailfiles': true, 'dockerMode': true, 'dockerProblem': ''});
    expect(info.sailfiles && info.dockerMode, isTrue);
    expect(info.dockerProblem, isNull);
    expect(ServerInfo.fromJson({'dockerProblem': 'no docker'}).dockerProblem, 'no docker');
    expect(ServerInfo.fromJson({}).sailfiles, isFalse);

    final s = SessionInfo.fromJson({'id': 's', 'state': 'starting', 'docker': true, 'preparing': 'build'});
    expect(s.docker, isTrue);
    expect(s.preparing, 'build');
    expect(SessionInfo.fromJson({'id': 's', 'state': 'idle', 'preparing': ''}).preparing, isNull);
    expect(SessionInfo.fromJson({'id': 's', 'state': 'idle'}).docker, isFalse);
  });

  Future<Future<bool>> open(WidgetTester tester, _Server server) async {
    await tester.binding.setSurfaceSize(const Size(1000, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    late Future<bool> result;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  result = showSailfileDialog(context, server, Project(id: 'p1', name: 'shop', path: '/p/shop')),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return result;
  }

  String editorText(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!.text;

  testWidgets('a project without a Sailfile picks a template, or writes its own', (tester) async {
    final server = _Server();
    final result = await open(tester, server);
    // The first template is picked to begin with.
    expect(editorText(tester), 'FROM debian:stable\n');
    expect(find.text('기본 도구'), findsOneWidget);

    await tester.tap(find.text('Node.js'));
    await tester.pump();
    expect(editorText(tester), 'FROM node:lts\n');
    expect(find.text('Node.js LTS'), findsOneWidget);

    await tester.tap(find.text('직접 작성'));
    await tester.pump();
    expect(editorText(tester), contains('FROM debian:stable'));
    await tester.enterText(find.byType(TextField), 'FROM ubuntu:24.04\nRUN apt-get update\n');

    await tester.tap(find.text('저장하고 세션 만들기'));
    await tester.pumpAndSettle();
    expect(server.saved, 'p1:FROM ubuntu:24.04\nRUN apt-get update\n');
    expect(await result, isTrue);
  });

  testWidgets('a Sailfile the server refuses stays open with the reason; cancelling makes no session', (tester) async {
    final server = _Server()..refuse = 'Sailfile에 FROM 줄이 있어야 합니다';
    final result = await open(tester, server);
    await tester.enterText(find.byType(TextField), 'RUN true\n');
    await tester.tap(find.text('저장하고 세션 만들기'));
    await tester.pumpAndSettle();
    expect(find.text('Sailfile에 FROM 줄이 있어야 합니다'), findsOneWidget);
    expect(server.saved, isNull);

    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
  });
}

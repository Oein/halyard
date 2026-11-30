import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  Widget app(Widget child) => MaterialApp(
    theme: buildTheme(Brightness.dark),
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets("agents running while Claude waits pulse; Claude's own turn spins", (tester) async {
    await tester.pumpWidget(app(const StatusIcon(SessionState.idle, agents: true)));
    expect(find.byType(AgentsPulse), findsOneWidget);
    expect(find.descendant(of: find.byType(StatusIcon), matching: find.byType(RotationTransition)), findsNothing);
    expect(find.bySemanticsLabel('에이전트 실행 중'), findsOneWidget);

    await tester.pumpWidget(app(const StatusIcon(SessionState.working, agents: true)));
    expect(find.byType(AgentsPulse), findsNothing, reason: "Claude's turn wins");
    expect(find.descendant(of: find.byType(StatusIcon), matching: find.byType(RotationTransition)), findsOneWidget);

    await tester.pumpWidget(app(const StatusIcon(SessionState.idle)));
    expect(find.byType(AgentsPulse), findsNothing);
    expect(find.bySemanticsLabel('대기'), findsOneWidget);
  });

  test('a session is agents-only when idle with an agent or workflow running', () {
    SessionInfo s(
      String state, {
      List<Map<String, dynamic>> agents = const [],
      List<Map<String, dynamic>> tasks = const [],
    }) => SessionInfo.fromJson({'id': 'a', 'state': state, 'cwd': '/', 'agents': agents, 'tasks': tasks});
    final running = [
      {'id': 'x', 'running': true},
    ];
    expect(s('idle', agents: running).agentsOnly, isTrue);
    expect(s('working', agents: running).agentsOnly, isFalse);
    expect(s('idle').agentsOnly, isFalse);
    expect(
      s(
        'idle',
        tasks: [
          {'id': 't', 'running': true},
        ],
      ).agentsOnly,
      isFalse,
      reason: 'a dev server in the background is not agents at work',
    );
  });
}

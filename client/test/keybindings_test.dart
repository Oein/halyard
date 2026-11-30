import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/keybindings.dart';
import 'package:remote_cl/ui/theme.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  test('shortcuts are kept as text and read back', () {
    const a = SingleActivator(LogicalKeyboardKey.keyN, meta: true, shift: true);
    final b = decodeShortcut(encodeShortcut(a))!;
    expect(sameShortcut(a, b), isTrue);
    expect(b.meta && b.shift && !b.control && !b.alt, isTrue);
    expect(decodeShortcut(''), isNull);
  });

  test("the user's keys replace the menus' own, or take one away", () {
    final menus = [
      CommandMenu('파일', [
        Command('새 세션', id: 'session.new', shortcut: const SingleActivator(LogicalKeyboardKey.keyN, meta: true)),
        null,
        CommandMenu('더', [
          Command('닫기', id: 'tab.close', shortcut: const SingleActivator(LogicalKeyboardKey.keyW, meta: true)),
        ]),
      ]),
    ];
    final bound = bindKeys(menus, {
      'session.new': encodeShortcut(const SingleActivator(LogicalKeyboardKey.keyT, control: true)),
      'tab.close': '',
    });
    final cmds = commandsOf(bound);
    expect(cmds.map((c) => c.$2.id), ['session.new', 'tab.close']);
    expect(cmds[0].$2.shortcut!.trigger, LogicalKeyboardKey.keyT);
    expect(cmds[0].$2.shortcut!.control, isTrue);
    expect(cmds[1].$2.shortcut, isNull);
    expect(cmds[1].$1, '파일 › 더');
  });

  testWidgets('a command takes the keys pressed, and is warned of a clash', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    await tester.binding.setSurfaceSize(const Size(900, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final commands = [
      ('파일', Command('새 세션', id: 'session.new', shortcut: const SingleActivator(LogicalKeyboardKey.keyN, meta: true))),
      ('파일', Command('탭 닫기', id: 'tab.close', shortcut: const SingleActivator(LogicalKeyboardKey.keyW, meta: true))),
    ];
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(child: KeybindingsSettings(commands: commands)),
          ),
        ),
      ),
    );
    await tester.tap(find.text('새 세션'));
    await tester.pumpAndSettle();
    expect(find.text('키 조합을 누르세요'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();
    expect(app.keybindings['session.new'], encodeShortcut(const SingleActivator(LogicalKeyboardKey.keyW, meta: true)));
    // Now the same keys as 탭 닫기: both warn.
    expect(find.byIcon(Icons.warning_amber_rounded), findsNWidgets(2));
    // Back to its own.
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(app.keybindings.containsKey('session.new'), isFalse);
    expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
  });
}

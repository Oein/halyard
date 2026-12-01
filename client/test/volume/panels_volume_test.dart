// Files, history, ports, background jobs, the terminal's bars and toasts
// with a lot in them.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/files_screen.dart';
import 'package:remote_cl/ui/history_screen.dart';
import 'package:remote_cl/ui/jobs.dart';
import 'package:remote_cl/ui/ports_screen.dart';
import 'package:remote_cl/ui/terminal_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';
import 'package:xterm/xterm.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key, this.fn)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final dynamic Function(String method, Object? params) fn;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      fn(method, params);
}

Future<List<String>> _pump(
  WidgetTester tester,
  Widget child,
  Size size, {
  double keyboard = 0,
  double textScale = 1,
  int frames = 4,
}) async {
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), home: child));
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

void main() {
  tearDown(() => debugIsDesktop = null);

  for (final (name, size) in [('phone', const Size(390, 844)), ('small desktop', const Size(1000, 640))]) {
    testWidgets('files: 20000 entries with long names, a deep path, on $name', (tester) async {
      debugIsDesktop = name != 'phone';
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      const root = '/srv/app';
      final deep = '$root/${List.generate(30, (i) => 'folder-$i-with-a-long-name').join('/')}';
      final conn = _FnConn(key, (method, params) {
        if (method == 'fs.list') {
          return {
            'path': deep,
            'parent': root,
            'entries': [
              for (var i = 0; i < 20000; i++)
                {'name': 'a-file-with-a-very-long-name-${'n' * 60}-$i.png', 'dir': i < 100, 'size': 123456789},
            ],
          };
        }
        return {};
      });
      final errors = await _pump(tester, FilesScreen(conn: conn, root: root, title: 'project ${'p' * 100}'), size);
      final rows =
          find.byIcon(Icons.download_outlined).evaluate().length + find.byIcon(Icons.chevron_right).evaluate().length;
      // ignore: avoid_print
      print('$name files: errors=$errors; rows built ~$rows');
      expect(errors, isEmpty);
      expect(rows, lessThan(200), reason: 'lazy list');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('history: 5000 sessions with long titles on a phone', (tester) async {
    debugIsDesktop = false;
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      if (method == 'project.history') {
        return [
          for (var i = 0; i < 5000; i++)
            {
              'claudeSessionId': 'id$i',
              'title': 'session $i ${'title ' * 50}',
              'firstPrompt': 'prompt ${'p ' * 400}',
              'archived': i % 3 == 0,
              'known': i % 3 == 1,
            },
        ];
      }
      return {};
    });
    final errors = await _pump(
      tester,
      HistoryScreen(
        conn: conn,
        project: Project(id: 'p', name: 'project ${'n' * 100}', path: '/srv'),
      ),
      const Size(390, 844),
    );
    // ignore: avoid_print
    print('history: errors=$errors; tiles built ${find.byType(ListTile).evaluate().length}');
    expect(errors, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('history: a huge error body overflows the empty state', (tester) async {
    debugIsDesktop = false;
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) {
      if (method == 'project.history') throw Exception(List.filled(200, 'a line of an error').join('\n'));
      return {};
    });
    final errors = await _pump(
      tester,
      HistoryScreen(
        conn: conn,
        project: Project(id: 'p', name: 'p', path: '/srv'),
      ),
      const Size(390, 844),
    );
    final retry = find.text('다시 시도');
    // ignore: avoid_print
    print(
      'history error: errors=$errors; retry button at ${retry.evaluate().isEmpty ? '-' : tester.getRect(retry).top.round()}',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('ports: 300 opened, 100 shared, phone with the keyboard up', (tester) async {
    debugIsDesktop = false;
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => {});
    for (var i = 0; i < 300; i++) {
      conn.ports.markOpened(4000 + i);
    }
    conn.sessions['s'] = SessionInfo.fromJson({
      'id': 's',
      'title': 'a session with a long title ${'t' * 100}',
      'ports': [
        for (var i = 0; i < 100; i++) {'port': 60000 + i, 'label': 'label ${'l' * 100}', 'path': '/'},
      ],
    });
    final errors = await _pump(tester, PortsScreen(conn: conn), const Size(390, 844), keyboard: 336);
    // ignore: avoid_print
    print('ports: errors=$errors; rows built ${find.byIcon(Icons.open_in_new).evaluate().length}');
    expect(errors, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a background job whose problem is long', (tester) async {
    debugIsDesktop = false;
    final job = BackgroundJob.fromJson({
      'id': 'j',
      'name': 'job ${'n' * 100}',
      'cwd': '/Users/someone/${'deep/' * 40}folder',
      'cwdProblem': 'missing',
    });
    // ignore: avoid_print
    print('job problem text: ${job.problem}');
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _FnConn(key, (method, params) => {});
    final errors = await _pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(onPressed: () => showJobTerminal(context, conn, job), child: const Text('open')),
        ),
      ),
      const Size(390, 844),
    );
    await tester.tap(find.text('open'));
    final errs = <String>[];
    final old = FlutterError.onError;
    FlutterError.onError = (d) => errs.add(d.exceptionAsString().split('\n').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    FlutterError.onError = old;
    // ignore: avoid_print
    print('job unreachable: errors=${[...errors, ...errs]}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a huge error toast', (tester) async {
    debugIsDesktop = false;
    final errors = await _pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showError(context, Exception(List.filled(200, 'rpc error detail').join('\n'))),
            child: const Text('go'),
          ),
        ),
      ),
      const Size(390, 844),
    );
    await tester.tap(find.text('go'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final bar = find.byType(SnackBar);
    // ignore: avoid_print
    print('toast: errors=$errors; snack bar rect ${tester.getRect(bar)}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('terminal key bar at a large text scale', (tester) async {
    debugIsDesktop = false;
    final t = Terminal();
    final errors = await _pump(
      tester,
      Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: TerminalKeyBar(terminal: t, mods: StickyMods(t), onHide: () {}),
        ),
      ),
      const Size(390, 844),
      textScale: 2,
    );
    final esc = tester.getSize(find.text('esc'));
    final key = tester.getSize(find.ancestor(of: find.text('esc'), matching: find.byType(AnimatedContainer)).first);
    // ignore: avoid_print
    print('key bar x2: errors=$errors; esc label $esc in a key $key');
    await tester.pumpWidget(const SizedBox());
  });
}

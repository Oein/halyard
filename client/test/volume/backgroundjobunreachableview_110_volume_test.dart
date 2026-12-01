// A background job whose folder cannot be reached: the "unreachable" view in
// place of its terminal, with a deep cwd, on small and short screens and at
// large text scales.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/jobs.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async => {};
}

void main() {
  tearDown(() => debugIsDesktop = null);

  const cwd = '/Users/someone/projects/company/monorepo/packages/feature-module/.claude/worktrees/fix-branch';
  final deepCwd = '/Users/someone/${'a-deep-folder-name/' * 20}folder';
  final cases = <(String, Size, double, bool, String, String)>[
    ('phone', const Size(390, 844), 1, false, 'denied', cwd),
    ('phone', const Size(390, 844), 1, false, 'missing', cwd),
    ('small phone', const Size(320, 568), 1, false, 'denied', cwd),
    ('landscape phone', const Size(844, 390), 1, false, 'denied', cwd),
    ('phone at text scale 1.3', const Size(390, 844), 1.3, false, 'denied', cwd),
    ('phone at text scale 2', const Size(390, 844), 2, false, 'denied', cwd),
    ('small desktop', const Size(1000, 640), 1, true, 'denied', cwd),
    ('tablet', const Size(820, 1180), 1, false, 'denied', cwd),
    // Deep (about 400 characters) folders on small or short phones.
    ('small phone', const Size(320, 568), 1, false, 'denied', deepCwd),
    ('landscape phone', const Size(844, 390), 1, false, 'denied', deepCwd),
  ];
  for (final (name, size, scale, desktop, problem, folder) in cases) {
    testWidgets('unreachable job ($problem), ${folder.length}-char cwd, on $name', (tester) async {
      debugIsDesktop = desktop;
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final job = BackgroundJob.fromJson({'id': 'j', 'name': 'job ${'n' * 100}', 'cwd': folder, 'cwdProblem': problem});
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(onPressed: () => showJobTerminal(context, conn, job), child: const Text('open')),
            ),
          ),
        ),
      );
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      try {
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
      } finally {
        FlutterError.onError = old;
      }
      // The explanation's last words must be on screen (reachable).
      final body = find.textContaining(problem == 'denied' ? '다시 여세요' : '지우세요');
      expect(body, findsOneWidget);
      final rect = tester.getRect(body);
      // ignore: avoid_print
      print('$name/$problem: errors=$errors; body rect $rect');
      expect(errors, isEmpty, reason: 'layout overflow in the unreachable view on $name');
      expect(rect.bottom, lessThanOrEqualTo(size.height));
      await tester.pumpWidget(const SizedBox());
    });
  }
}

// EmptyState error bodies: an RPC error that runs to many lines (a stack trace,
// a gh/git error dump) shown in the history screen's error state. The page
// must not overflow and its retry button must stay on screen and tappable.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/history_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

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

// A Go panic-like trace of about 80 lines.
final _trace = [
  'rpc error: project.history: open /home/u/.claude/projects/-srv/abc.jsonl: too many open files',
  for (var i = 0; i < 40; i++) ...[
    'github.com/oein/remote-cl/server/internal/claude.(*Reader).scan(0xc000123456, {0x1234, 0x5})',
    '\t/srv/remote-cl/server/internal/claude/transcript.go:${100 + i} +0x1a4',
  ],
].join('\n');

Future<List<String>> _pump(WidgetTester tester, Widget child, Size size) async {
  await tester.binding.setSurfaceSize(size);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
  try {
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.dark), home: child));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  } finally {
    FlutterError.onError = old;
  }
  return errors;
}

void main() {
  for (final size in [const Size(390, 844), const Size(1000, 640)]) {
    testWidgets('history error state with a long trace @ $size: no overflow, retry on screen', (tester) async {
      debugIsDesktop = size.width > 900;
      addTearDown(() => debugIsDesktop = null);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      var calls = 0;
      final conn = _FnConn(key, (method, params) {
        if (method == 'project.history') {
          calls++;
          throw Exception(_trace);
        }
        return {};
      });
      final errors = await _pump(
        tester,
        HistoryScreen(
          conn: conn,
          project: Project(id: 'p', name: 'p', path: '/srv'),
        ),
        size,
      );
      final retry = find.text('다시 시도');
      expect(retry, findsOneWidget);
      final r = tester.getRect(retry);
      // ignore: avoid_print
      print('history error @ $size: errors=$errors; retry at ${r.top.round()}');
      expect(errors.where((e) => e.contains('overflowed')), isEmpty);
      expect(r.bottom, lessThanOrEqualTo(size.height));
      expect(r.top, greaterThanOrEqualTo(0));
      final before = calls;
      await tester.tap(retry, warnIfMissed: false);
      await tester.pump();
      expect(calls, before + 1, reason: 'retry did not receive the tap');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('bare EmptyState with an 80-line body on a phone: no overflow, action reachable', (tester) async {
    var tapped = false;
    final errors = await _pump(
      tester,
      Scaffold(
        body: EmptyState(
          icon: Icons.error_outline,
          title: '불러오지 못했습니다',
          body: _trace,
          action: TextButton(onPressed: () => tapped = true, child: const Text('다시 시도')),
        ),
      ),
      const Size(390, 844),
    );
    expect(errors.where((e) => e.contains('overflowed')), isEmpty);
    final retry = find.text('다시 시도');
    expect(tester.getRect(retry).bottom, lessThanOrEqualTo(844));
    await tester.tap(retry);
    expect(tapped, isTrue);
  });
}

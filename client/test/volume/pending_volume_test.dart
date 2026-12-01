// Observes how pending requests (permission, question, plan, menu cards),
// dialogs and toasts hold up under large content at phone, tablet and
// desktop sizes. Prints measurements; asserts only that it ran.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/permission_card.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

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

class _Device {
  const _Device(this.name, this.size, {this.inset = 0, this.phone = false});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
}

const _devices = [
  _Device('phone', Size(390, 844), phone: true),
  _Device('phone+kb', Size(390, 844), inset: 336, phone: true),
  _Device('tablet', Size(820, 1180)),
  _Device('desktop', Size(1280, 800)),
  _Device('small desktop', Size(1000, 640)),
];

PermissionRequest _bash(String id, String command) => PermissionRequest(
  sessionId: 's',
  requestId: id,
  kind: 'tool',
  toolName: 'Bash',
  input: {'command': command},
  suggestions: [
    {
      'type': 'addRules',
      'rules': [
        for (var i = 0; i < 6; i++) {'toolName': 'Bash', 'ruleContent': 'some-really-long-command-prefix-number-$i:*'},
      ],
    },
    {'type': 'setMode', 'mode': 'acceptEdits'},
  ],
  createdAt: DateTime(2026, 1, 1, 0, 0, int.parse(id.replaceAll(RegExp(r'\D'), '0'))),
);

PermissionRequest _question() => PermissionRequest(
  sessionId: 's',
  requestId: 'q1',
  kind: 'question',
  toolName: 'AskUserQuestion',
  input: {
    'questions': [
      for (var q = 0; q < 4; q++)
        {
          'question': 'Question $q: ${'which of these long options should we take for the refactor? ' * 3}',
          'header': 'Header $q',
          'multiSelect': q.isOdd,
          'options': [
            for (var o = 0; o < 4; o++)
              {
                'label': 'Option $o ${'with a pretty long label that goes on and on ' * 3}',
                'description': 'Description $o ' * 30,
              },
          ],
        },
    ],
  },
);

PermissionRequest _menu(int n) => PermissionRequest(
  sessionId: 's',
  requestId: 'm1',
  kind: 'menu',
  input: {
    'title': 'Pick one ${'very long title ' * 10}',
    'body': 'Body line ${'that is long ' * 80}',
    'options': [
      for (var i = 1; i <= n; i++)
        {'number': i, 'label': 'Option $i ${'long label ' * 8}', 'description': 'desc ' * 20},
    ],
    'selected': 1,
  },
);

PermissionRequest _plan() => PermissionRequest(
  sessionId: 's',
  requestId: 'p1',
  kind: 'menu',
  input: {
    'kind': 'plan',
    'options': [
      {'number': 1, 'label': 'Yes, and use auto mode'},
      {'number': 2, 'label': 'Yes, and auto-accept edits'},
      {'number': 3, 'label': 'Yes, manually approve edits'},
      {'number': 4, 'label': 'No, keep planning'},
      {'number': 5, 'label': 'Tell Claude what to change', 'input': true},
    ],
  },
);

void _view(WidgetTester tester, _Device d) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  }
  addTearDown(tester.view.reset);
}

class _Run {
  final errors = <String>[];
}

Future<_Run> _pump(
  WidgetTester tester,
  _Device d,
  List<PermissionRequest> reqs, {
  List<TimelineEvent> events = const [],
  Future<void> Function()? after,
}) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  _view(tester, d);
  final run = _Run();
  final old = FlutterError.onError;
  FlutterError.onError = (e) => run.errors.add(e.exceptionAsString().split('\n').first);
  addTearDown(() => FlutterError.onError = old);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: d.phone
          ? SessionView(conn: conn, sessionId: 's')
          : Scaffold(
              body: SessionView(conn: conn, sessionId: 's', embedded: true),
            ),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T' * 200}));
  if (events.isNotEmpty) ctl.addEvents(events);
  for (final r in reqs) {
    ctl.addPending(r);
  }
  await tester.pump();
  await tester.pump();
  if (after != null) await after();
  return run;
}

void _report(WidgetTester tester, String label, _Device d, _Run run, List<String> controls) {
  final visible = d.size.height - d.inset;
  final b = StringBuffer('[$label @ ${d.name}] errors=${run.errors.toSet().toList()}');
  for (final c in controls) {
    final f = find.text(c);
    if (f.evaluate().isEmpty) {
      b.write(' | "$c": not built');
      continue;
    }
    for (final e in f.evaluate()) {
      final one = find.byElementPredicate((x) => x == e);
      final r = tester.getRect(one);
      final hit = one.hitTestable().evaluate().isNotEmpty;
      b.write(' | "$c" top=${r.top.toStringAsFixed(0)} hit=$hit');
    }
  }
  for (final e in find.byType(PermissionCard).evaluate()) {
    final r = tester.getRect(find.byElementPredicate((x) => x == e));
    final vp = tester.getRect(
      find.ancestor(of: find.byElementPredicate((x) => x == e), matching: find.byType(SingleChildScrollView)).first,
    );
    b.write(
      ' | card ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)}'
      ' viewport ${vp.top.toStringAsFixed(0)}..${vp.bottom.toStringAsFixed(0)}',
    );
  }
  final comp = find.byKey(const ValueKey('composer'));
  if (comp.evaluate().isNotEmpty) {
    final r = tester.getRect(comp);
    b.write(' | composerBox ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)}');
  }
  final fields = find.byType(TextField);
  if (fields.evaluate().isNotEmpty) {
    final r = tester.getRect(fields.last);
    b.write(' | composer top=${r.top.toStringAsFixed(0)} h=${r.height.toStringAsFixed(0)} (visible $visible)');
  }
  // ignore: avoid_print
  print(b);
}

void main() {
  perfMain();
  final hugeBash = [for (var i = 0; i < 400; i++) 'echo "line $i ${'x' * 120}"'].join('\n');

  for (final d in _devices) {
    testWidgets('one huge Bash request @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_bash('r1', hugeBash)]);
      _report(tester, 'bash', d, run, ['허용', '거부…', '터미널에서 답하기']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('two huge Bash requests @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_bash('r1', hugeBash), _bash('r2', hugeBash)]);
      _report(tester, 'bash x2', d, run, ['허용', '거부…']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('three requests @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_bash('r1', hugeBash), _bash('r2', 'ls'), _bash('r3', 'pwd')]);
      _report(tester, 'bash x3', d, run, ['허용']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('deny reason opened @ ${d.name}', (tester) async {
      final run = await _pump(
        tester,
        d,
        [_bash('r1', hugeBash)],
        after: () async {
          await tester.ensureVisible(find.text('거부…'));
          await tester.pump();
          await tester.tap(find.text('거부…'));
          await tester.pump();
        },
      );
      _report(tester, 'deny', d, run, ['거부', '뒤로']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('question form @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_question()]);
      _report(tester, 'question', d, run, ['답하기', '건너뛰기']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('menu with 200 options @ ${d.name}', (tester) async {
      final run = await _pump(tester, d, [_menu(200)]);
      _report(tester, 'menu', d, run, ['취소 (Esc)']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('long plan @ ${d.name}', (tester) async {
      final plan = [for (var i = 0; i < 300; i++) '## Step $i\n\n- do thing $i ${'and more ' * 20}'].join('\n\n');
      final run = await _pump(
        tester,
        d,
        [_plan()],
        events: [
          TimelineEvent(seq: 1, kind: EventKind.toolUse, toolName: 'ExitPlanMode', input: {'plan': plan}),
        ],
      );
      _report(tester, 'plan', d, run, ['승인 · 자동 모드로 진행', '계속 계획하기', '취소 (Esc)']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('big MultiEdit @ ${d.name}', (tester) async {
      final edits = [
        for (var e = 0; e < 40; e++)
          {
            'old_string': [for (var i = 0; i < 80; i++) 'old $e $i'].join('\n'),
            'new_string': [for (var i = 0; i < 80; i++) 'new $e $i'].join('\n'),
          },
      ];
      final req = PermissionRequest(
        sessionId: 's',
        requestId: 'e1',
        kind: 'tool',
        toolName: 'MultiEdit',
        input: {'file_path': '/a/${'deep/' * 40}file.dart', 'edits': edits},
      );
      final sw = Stopwatch()..start();
      final run = await _pump(tester, d, [req]);
      final first = sw.elapsedMilliseconds;
      _report(tester, 'multiedit (first ${first}ms)', d, run, ['허용']);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final d in _devices) {
    testWidgets('confirm dialog with a long body @ ${d.name}', (tester) async {
      debugIsDesktop = !d.phone;
      addTearDown(() => debugIsDesktop = null);
      _view(tester, d);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
      addTearDown(() => FlutterError.onError = old);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Builder(
            builder: (c) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => confirmAction(
                    c,
                    title: 'Title ${'long ' * 40}',
                    body: 'Body ${'long text ' * 600}',
                    confirm: 'OK',
                  ),
                  child: const Text('go'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      final ok = tester.getRect(find.text('OK'));
      final body = find.textContaining('Body ');
      final para = tester.renderObject(body) as dynamic;
      final scroll = find.descendant(of: find.byType(AlertDialog), matching: find.byType(Scrollable));
      // ignore: avoid_print
      print(
        '[confirm @ ${d.name}] errors=$errors OK.bottom=${ok.bottom} visible=${d.size.height - d.inset} '
        'bodyHeight=${para.size.height} bodyOverflow=${para.didExceedMaxLines} scrollables=${scroll.evaluate().length}',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('toast with long text @ ${d.name}', (tester) async {
      debugIsDesktop = !d.phone;
      addTearDown(() => debugIsDesktop = null);
      _view(tester, d);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
      addTearDown(() => FlutterError.onError = old);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Builder(
            builder: (c) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showToast(c, 'Error: ${'stack frame line ' * 300}', actionLabel: '열기'),
                  child: const Text('go'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      final bar = tester.getRect(find.byType(SnackBar));
      final action = find.text('열기');
      final ar = action.evaluate().isEmpty ? null : tester.getRect(action);
      // ignore: avoid_print
      print(
        '[toast @ ${d.name}] errors=$errors bar=${bar.top.toStringAsFixed(0)}..${bar.bottom.toStringAsFixed(0)} '
        'h=${bar.height.toStringAsFixed(0)} action=${ar?.top.toStringAsFixed(0)} screen=${d.size.height}',
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}

void perfMain() {
  const d = _Device('desktop', Size(1280, 800));
  Future<int> rebuildMs(WidgetTester tester) async {
    final sw = Stopwatch()..start();
    for (var i = 0; i < 10; i++) {
      final ctl = (tester.state(find.byType(SessionView)) as dynamic).ctl;
      ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': i.isEven ? 'waiting' : 'working', 'running': true}));
      await tester.pump();
    }
    return sw.elapsedMilliseconds ~/ 10;
  }

  testWidgets('rebuild cost: small vs huge pending card', (tester) async {
    await _pump(tester, d, [_bash('r1', 'ls')]);
    final small = await rebuildMs(tester);
    await tester.pumpWidget(const SizedBox());
    final edits = [
      for (var e = 0; e < 40; e++)
        {
          'old_string': [for (var i = 0; i < 80; i++) 'old $e $i'].join('\n'),
          'new_string': [for (var i = 0; i < 80; i++) 'new $e $i'].join('\n'),
        },
    ];
    await _pump(tester, d, [
      PermissionRequest(
        sessionId: 's',
        requestId: 'e1',
        kind: 'tool',
        toolName: 'MultiEdit',
        input: {'file_path': '/a.dart', 'edits': edits},
      ),
    ]);
    final big = await rebuildMs(tester);
    // ignore: avoid_print
    print('[perf] per status update: small card ${small}ms, 40x160-line MultiEdit ${big}ms');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('one 300k-char single-line Bash command', (tester) async {
    final sw = Stopwatch()..start();
    final run = await _pump(tester, d, [_bash('r1', 'echo ${'a' * 300000}')]);
    // ignore: avoid_print
    print('[perf] 300k single-line bash first frame ${sw.elapsedMilliseconds}ms errors=${run.errors}');
    final big = await rebuildMs(tester);
    // ignore: avoid_print
    print('[perf] 300k single-line bash per status update ${big}ms');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('question chips: long labels', (tester) async {
    const ph = _Device('phone', Size(390, 844), phone: true);
    final run = await _pump(tester, ph, [_question()]);
    final chip = find.textContaining('Option 0 with').first;
    final para = tester.renderObject(chip) as dynamic;
    // ignore: avoid_print
    print(
      '[chips] errors=${run.errors} label size=${para.size} needs=${para.getMinIntrinsicHeight(para.size.width as double)} '
      'maxLines=${para.maxLines} overflow=${para.overflow} softWrap=${para.softWrap} exceeded=${para.didExceedMaxLines} '
      'option=${tester.getSize(find.ancestor(of: chip, matching: find.byType(InkWell)).first)}',
    );
    final sw = Stopwatch()..start();
    final field = find.widgetWithText(TextField, '직접 답하기').first;
    for (var i = 0; i < 20; i++) {
      await tester.enterText(field, 'x' * i);
      await tester.pump();
    }
    // ignore: avoid_print
    print('[chips] per keystroke in 직접 답하기: ${sw.elapsedMilliseconds ~/ 20}ms');
    await tester.pumpWidget(const SizedBox());
  });
}

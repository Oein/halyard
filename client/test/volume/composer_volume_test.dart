// Observes how the session view copes with large volumes of content.
// Each test prints what it found ("VOLUME: ...") rather than failing, so the
// whole set runs and reports.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/state/session_controller.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

List<Map<String, dynamic>> commands = const [];
List<Map<String, dynamic>> files = const [];

class _Conn extends ServerConn {
  _Conn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'session.commands') return commands;
    if (method == 'fs.complete') return files;
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

class Setup {
  Setup(this.name, this.size, {this.keyboard = 0, this.desktop = false, this.pane});
  final String name;
  final Size size;
  final double keyboard;
  final bool desktop;

  /// Width of the session's pane in a desktop split, when not the window.
  final double? pane;
}

final phone = Setup('phone 390x844', const Size(390, 844));
final phoneKb = Setup('phone 390x844 +kb336', const Size(390, 844), keyboard: 336);
final smallPhoneKb = Setup('phone 375x667 +kb260', const Size(375, 667), keyboard: 260);
final tinyPhone = Setup('phone 320x568', const Size(320, 568));
final tinyPhoneKb = Setup('phone 320x568 +kb253', const Size(320, 568), keyboard: 253);
final landscapeKb = Setup('phone landscape 844x390 +kb200', const Size(844, 390), keyboard: 200);
final tablet = Setup('tablet 820x1180', const Size(820, 1180));
final tabletKb = Setup('tablet 820x1180 +kb400', const Size(820, 1180), keyboard: 400);
final desktop = Setup('desktop 1280x800', const Size(1280, 800), desktop: true);
final smallDesktop = Setup('desktop 1000x640', const Size(1000, 640), desktop: true);
final narrowPane = Setup('desktop 1280x800 pane 260', const Size(1280, 800), desktop: true, pane: 260);

final all = [
  phone,
  phoneKb,
  smallPhoneKb,
  tinyPhone,
  tinyPhoneKb,
  landscapeKb,
  tablet,
  tabletKb,
  desktop,
  smallDesktop,
];

var _ids = 0;

class Run {
  final errors = <String>[];
  late _Conn conn;

  /// Each test its own session: drafts outlive views, by session id.
  final id = 's${_ids++}';
  SessionController get ctl => conn.controller(id);
}

Future<Run> pumpSession(
  WidgetTester tester,
  Setup s,
  Map<String, dynamic> info, {
  bool embedded = true,
  bool shellOpen = false,
}) async {
  final run = Run();
  debugIsDesktop = s.desktop;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = s.size;
  tester.view.viewInsets = FakeViewPadding(bottom: s.keyboard);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  run.conn = _Conn(key);
  final old = FlutterError.onError;
  FlutterError.onError = (d) {
    final where = RegExp(r'lib/ui/[a-z_]+\.dart:\d+').firstMatch(d.toString())?.group(0) ?? '?';
    run.errors.add('${d.exceptionAsString().split('\n').first} @ $where');
  };
  addTearDown(() {
    FlutterError.onError = old;
    debugIsDesktop = null;
    tester.view.reset();
  });
  Widget view = SessionView(conn: run.conn, sessionId: run.id, embedded: embedded, shellOpen: shellOpen);
  if (s.pane != null) {
    view = Row(
      children: [
        SizedBox(width: s.pane, child: view),
        const Expanded(child: SizedBox()),
      ],
    );
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(body: view),
    ),
  );
  run.ctl.updateInfo(SessionInfo.fromJson({'title': 'session', ...info, 'id': run.id}));
  await tester.pump();
  await tester.pump();
  return run;
}

/// Whether [f]'s rect is wholly inside the part of the screen above the keyboard.
String onScreen(WidgetTester tester, Setup s, Finder f, String what) {
  if (f.evaluate().isEmpty) return '$what: NOT BUILT';
  final r = tester.getRect(f.first);
  final visibleBottom = s.size.height - s.keyboard;
  final ok = r.top >= 0 && r.bottom <= visibleBottom + 0.5 && r.left >= 0 && r.right <= s.size.width + 0.5;
  return '$what ${ok ? 'visible' : 'OFF-SCREEN'} (${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)}, visible to ${visibleBottom.toStringAsFixed(0)})';
}

void report(String test, Setup s, Run run, List<String> notes) {
  final errs = run.errors.toSet();
  // ignore: avoid_print
  print('VOLUME [$test] ${s.name}: ${errs.isEmpty ? 'no errors' : 'ERRORS ${errs.join(' | ')}'}; ${notes.join('; ')}');
}

Future<void> done(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 2));
}

Map<String, dynamic> bashRequest(String id, {int lines = 80, int suggestions = 2}) => {
  'sessionId': 'x',
  'requestId': id,
  'kind': 'tool',
  'toolName': 'Bash',
  'input': {'command': List.generate(lines, (i) => 'echo line $i && ls -la /some/very/long/path/$i').join('\n')},
  'suggestions': [
    for (var i = 0; i < suggestions; i++)
      {
        'type': 'addRules',
        'rules': [
          {'toolName': 'Bash', 'ruleContent': 'npm run some-long-script-name-$i:*'},
        ],
      },
  ],
  'createdAt': DateTime(2026, 1, 1, 0, 0, int.parse(id.substring(1))).toIso8601String(),
};

Finder get sendButton => find.byIcon(Icons.send_rounded);
Finder get input => find.byType(TextField).last;

void main() {
  for (final s in all) {
    testWidgets('one pending Bash request with a long command: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'waiting',
        'pending': [bashRequest('r1', suggestions: 3)],
      });
      await tester.pump();
      final allow = find.text('허용');
      report('1 pending', s, run, [
        onScreen(tester, s, input, 'input'),
        onScreen(tester, s, sendButton, 'send'),
        onScreen(tester, s, allow, 'allow'),
        onScreen(tester, s, find.text('거부…'), 'deny'),
      ]);
      await done(tester);
    });

    testWidgets('three pending requests at once: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'waiting',
        'pending': [bashRequest('r1'), bashRequest('r2'), bashRequest('r3')],
      });
      report('3 pending', s, run, [
        onScreen(tester, s, input, 'input'),
        onScreen(tester, s, sendButton, 'send'),
        onScreen(tester, s, find.text('허용').first, 'first allow'),
      ]);
      await done(tester);
    });

    testWidgets('many attachments and uploads: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle'});
      for (var i = 0; i < 60; i++) {
        run.ctl.attachments.add(('id$i', 'a-very-long-attachment-file-name-number-$i-with-no-spaces-at-all.png'));
      }
      for (var i = 0; i < 20; i++) {
        run.ctl.uploads.add(UploadJob(UploadSource.bytes('upload-$i-long-name-for-a-file.bin', Uint8List(1))));
      }
      run.ctl.updateInfo(run.ctl.info!);
      await tester.pump();
      final chipsBox = find
          .ancestor(
            of: find.ancestor(of: find.byType(InputChip).first, matching: find.byType(Wrap)),
            matching: find.byType(ConstrainedBox),
          )
          .first;
      final h = tester.getSize(chipsBox).height;
      final chip = tester.getSize(find.byType(InputChip).first);
      report('60 attachments + 20 uploads', s, run, [
        'chips area ${h.toStringAsFixed(0)}px, chip ${chip.width.toStringAsFixed(0)}x${chip.height.toStringAsFixed(0)}',
        'built chips ${find.byType(InputChip).evaluate().length}',
        onScreen(tester, s, input, 'input'),
        onScreen(tester, s, sendButton, 'send'),
      ]);
      await done(tester);
    });

    testWidgets('a very long pasted text and a long word: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle', 'suggestion': 'x' * 400});
      await tester.enterText(input, List.generate(3000, (i) => 'line $i of a long paste').join('\n'));
      await tester.pump();
      final h1 = tester.getSize(input).height;
      await tester.enterText(input, 'a' * 20000);
      await tester.pump();
      final h2 = tester.getSize(input).height;
      report('long paste', s, run, [
        'input height multi-line ${h1.toStringAsFixed(0)} / one long word ${h2.toStringAsFixed(0)}',
        onScreen(tester, s, sendButton, 'send'),
      ]);
      await done(tester);
    });

    testWidgets('long suggestion, busy, bypass, ultracode, codex models: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'idle',
        'permissionMode': 'bypassPermissions',
        'ultracode': true,
        'effort': 'xhigh',
        'suggestion': 'Please refactor ' * 40,
      });
      final chip = find.byType(ActionChip);
      final notes = [
        if (chip.evaluate().isNotEmpty) 'suggestion chip ${tester.getSize(chip).width.toStringAsFixed(0)} wide',
        onScreen(tester, s, sendButton, 'send idle'),
      ];
      run.ctl.updateInfo(
        SessionInfo.fromJson({
          'id': run.id,
          'state': 'working',
          'permissionMode': 'bypassPermissions',
          'ultracode': true,
          'effort': 'xhigh',
        }),
      );
      await tester.pump();
      notes.add(onScreen(tester, s, sendButton, 'send busy'));
      notes.add(onScreen(tester, s, find.byIcon(Icons.stop), 'stop'));
      report('narrow row', s, run, notes);
      await done(tester);
    });

    testWidgets('a long exit error: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'exited',
        'exitError': List.generate(120, (i) => 'panic: goroutine $i [running]: main.foo(...)').join('\n'),
      });
      report('long exitError', s, run, [onScreen(tester, s, find.text('재개'), 'resume button')]);
      await done(tester);
    });
  }

  for (final s in [phone, phoneKb, tinyPhone, desktop, smallDesktop, narrowPane]) {
    testWidgets('the / list with thousands of long commands: ${s.name}', (tester) async {
      commands = [
        for (var i = 0; i < 3000; i++)
          {
            'name': 'plugin-with-a-long-name:command-number-$i-that-is-long',
            'description': '설명 ' * 60,
            'hint': '<some-long-argument-hint-$i> [optional-flag]',
            'source': 'plugin',
            'terminal': i.isEven,
          },
      ];
      addTearDown(() => commands = const []);
      final run = await pumpSession(tester, s, {'state': 'idle'});
      await tester.tap(input);
      await tester.pump();
      await tester.enterText(input, '/');
      await tester.pump();
      await tester.pump();
      final rows = find.textContaining('/plugin-with-a-long-name').evaluate().length;
      final list = find.byType(ListView);
      final notes = <String>['built rows $rows'];
      if (list.evaluate().isNotEmpty) {
        final r = tester.getRect(list.last);
        notes.add('list ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)}');
      }
      report('slash 3000', s, run, notes);
      await done(tester);
    });

    testWidgets('@ suggestions with deep paths: ${s.name}', (tester) async {
      files = [
        for (var i = 0; i < 500; i++) {'path': 'src/${'deeply/nested/' * 10}component_$i.dart'},
      ];
      addTearDown(() => files = const []);
      final run = await pumpSession(tester, s, {'state': 'idle'});
      await tester.tap(input);
      await tester.pump();
      await tester.enterText(input, 'look at @src');
      await tester.pump();
      await tester.pump();
      final rows = find.textContaining('component_').evaluate().length;
      final shown = find.textContaining('component_0.dart').evaluate().isNotEmpty;
      report('@ 500', s, run, ['built rows $rows', 'list built: $shown']);
      await done(tester);
    });
  }

  for (final s in [narrowPane, Setup('desktop 1280x800 pane 420', const Size(1280, 800), desktop: true, pane: 420)]) {
    testWidgets('header and composer in a narrow pane, everything on: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'working',
        'title': 'A session with a fairly long title that goes on',
        'permissionMode': 'bypassPermissions',
        'ultracode': true,
        'branch': 'feature/some-really-long-branch-name',
        'agents': [
          {'id': 'a1', 'running': true, 'description': 'x'},
        ],
        'tasks': [
          {'id': 't1', 'running': true, 'command': 'npm run dev'},
        ],
        'workflows': [
          {'id': 'w1', 'running': true, 'name': 'w'},
        ],
      });
      report('narrow pane', s, run, [
        onScreen(tester, s, sendButton, 'send'),
        onScreen(tester, s, find.byIcon(Icons.more_horiz), 'more menu'),
      ]);
      await done(tester);
    });
  }

  for (final s in [smallDesktop, desktop]) {
    testWidgets('shell panel open with a long input and attachments: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle'}, shellOpen: true);
      for (var i = 0; i < 20; i++) {
        run.ctl.attachments.add(('id$i', 'file-$i.png'));
      }
      run.ctl.updateInfo(run.ctl.info!);
      await tester.pump();
      await tester.enterText(input, List.generate(50, (i) => 'line $i').join('\n'));
      await tester.pump();
      report('shell open', s, run, [onScreen(tester, s, sendButton, 'send'), onScreen(tester, s, input, 'input')]);
      await done(tester);
    });
  }

  for (final s in [phone, tinyPhone, desktop]) {
    testWidgets('a long queued message and many of them: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'working'});
      run.ctl.addEvents([
        for (var i = 1; i <= 400; i++)
          TimelineEvent.fromJson({
            'seq': i,
            'kind': 'queued',
            'text': i == 400 ? List.generate(800, (j) => 'queued line $j').join('\n') : 'queued $i',
          }),
      ]);
      await tester.pump();
      await tester.pump();
      final built = find.textContaining('queued').evaluate().length;
      final waiting = find.text('대기 중 · Claude가 이어서 읽습니다').evaluate().length;
      report('400 queued', s, run, ['built queued texts $built', 'queued marks $waiting']);
      await done(tester);
    });

    testWidgets('a long error on an empty session: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle'});
      run.ctl.error = List.generate(200, (i) => 'error detail line $i').join('\n');
      run.ctl.updateInfo(run.ctl.info!);
      await tester.pump();
      report('long ctl.error', s, run, [onScreen(tester, s, sendButton, 'send')]);
      await done(tester);
    });
  }

  testWidgets('landscape phone with the keyboard: what takes the height', (tester) async {
    final run = await pumpSession(tester, landscapeKb, {'state': 'idle'});
    final composer = find.byKey(const ValueKey('composer'));
    final body = find.byType(SessionView);
    report('landscape heights', landscapeKb, run, [
      'view ${tester.getSize(body).height.toStringAsFixed(0)}',
      'composer ${tester.getSize(composer).height.toStringAsFixed(0)}',
      'input ${tester.getSize(input).height.toStringAsFixed(0)} maxLines ${tester.widget<TextField>(input).maxLines}',
    ]);
    await done(tester);
  });

  testWidgets('the / list on a landscape phone with the keyboard up', (tester) async {
    commands = [
      for (var i = 0; i < 50; i++) {'name': 'c$i', 'description': 'd'},
    ];
    addTearDown(() => commands = const []);
    final run = await pumpSession(tester, landscapeKb, {'state': 'idle'});
    await tester.tap(input);
    await tester.pump();
    await tester.enterText(input, '/');
    await tester.pump();
    await tester.pump();
    final r = tester.getRect(find.byType(ListView).last);
    report('slash landscape', landscapeKb, run, ['list ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)}']);
    await done(tester);
  });

  for (final s in [tinyPhone, phone]) {
    testWidgets('an upload with progress and a long name: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle'});
      final job = UploadJob(UploadSource.bytes('${'long-name-' * 20}.mov', Uint8List(1)));
      job.progress.value = 0.42;
      run.ctl.uploads.add(job);
      run.ctl.updateInfo(run.ctl.info!);
      await tester.pump();
      report('upload chip', s, run, [onScreen(tester, s, find.byTooltip('올리기 취소'), 'cancel')]);
      await done(tester);
    });

    testWidgets('pending requests in the terminal view: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'waiting',
        'agent': 'codex',
        'chat': false,
        'pending': [bashRequest('r1'), bashRequest('r2')],
      });
      report('terminal view 2 pending', s, run, []);
      await done(tester);
    });

    testWidgets('a long question with many options: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {
        'state': 'waiting',
        'pending': [
          {
            'sessionId': 'x',
            'requestId': 'q1',
            'kind': 'question',
            'input': {
              'questions': [
                for (var q = 0; q < 4; q++)
                  {
                    'question': '질문 $q ${'아주 긴 질문 ' * 30}',
                    'header': 'H$q',
                    'multiSelect': false,
                    'options': [
                      for (var i = 0; i < 12; i++) {'label': '선택지 $i ${'긴 라벨 ' * 20}', 'description': 'd' * 300},
                    ],
                  },
              ],
            },
          },
        ],
      });
      report('question', s, run, [
        onScreen(tester, s, find.text('답하기'), 'answer'),
        onScreen(tester, s, input, 'input'),
      ]);
      await done(tester);
    });
  }

  for (final s in [phone, desktop]) {
    testWidgets('typing one character into a huge input: ${s.name}', (tester) async {
      final run = await pumpSession(tester, s, {'state': 'idle'});
      final field = tester.widget<TextField>(input);
      final times = <String>[];
      for (final size in [1000, 100000, 1000000]) {
        final base = List.generate(size ~/ 50, (i) => 'line $i of a pasted log with some words in it ok').join('\n');
        field.controller!.text = base;
        await tester.pump();
        final sw = Stopwatch()..start();
        for (var k = 0; k < 5; k++) {
          field.controller!.value = TextEditingValue(
            text: '$base$k',
            selection: TextSelection.collapsed(offset: base.length + 1),
          );
          await tester.pump();
        }
        times.add('${size ~/ 1000}KB: ${(sw.elapsedMilliseconds / 5).toStringAsFixed(1)}ms/keystroke');
      }
      report('keystroke cost', s, run, times);
      await done(tester);
    });
  }

  testWidgets('phone app bar (not embedded) with a long title and branch', (tester) async {
    final run = await pumpSession(tester, tinyPhone, {
      'state': 'working',
      'title': 'T' * 300,
      'branch': 'b' * 300,
      'permissionMode': 'bypassPermissions',
    }, embedded: false);
    report('phone app bar', tinyPhone, run, [onScreen(tester, tinyPhone, find.byIcon(Icons.more_horiz), 'more')]);
    await done(tester);
  });
}

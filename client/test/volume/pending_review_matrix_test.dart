// Review matrix for the pending-request region and the composer: every
// card kind, Claude and Codex sessions, phones (with and without the
// keyboard), a tablet and desktops. No layout errors, the card's main
// answer and the composer's Send in view and tappable.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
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
  const _Device(this.name, this.size, {this.inset = 0, this.phone = true});
  final String name;
  final Size size;
  final double inset;
  final bool phone;
  double get visible => size.height - inset;
}

const _devices = [
  _Device('375x667', Size(375, 667)),
  _Device('375x667+kb260', Size(375, 667), inset: 260),
  _Device('390x844', Size(390, 844)),
  _Device('390x844+kb336', Size(390, 844), inset: 336),
  _Device('844x390', Size(844, 390)),
  _Device('tablet 820x1180', Size(820, 1180)),
  _Device('tablet 1180x820+kb320', Size(1180, 820), inset: 320),
  _Device('desktop 1000x640', Size(1000, 640), phone: false),
  _Device('desktop 1280x800', Size(1280, 800), phone: false),
];

final _long = [for (var i = 0; i < 80; i++) 'echo "line $i ${'x' * 60}"'].join('\n');

PermissionRequest _req(String kind, String id, int sec) => switch (kind) {
  'question' => PermissionRequest(
    sessionId: 's',
    requestId: id,
    kind: 'question',
    toolName: 'AskUserQuestion',
    createdAt: DateTime(2026, 1, 1, 0, 0, sec),
    input: {
      'questions': [
        for (var q = 0; q < 3; q++)
          {
            'question': '질문 $q ${'아주 긴 질문 ' * 20}',
            'header': 'H$q',
            'multiSelect': q.isOdd,
            'options': [
              for (var o = 0; o < 9; o++) {'label': '선택지 $o ${'긴 라벨 ' * 12}', 'description': '설명 ' * 40},
            ],
          },
      ],
    },
  ),
  'plan' => PermissionRequest(
    sessionId: 's',
    requestId: id,
    kind: 'menu',
    createdAt: DateTime(2026, 1, 1, 0, 0, sec),
    input: {
      'kind': 'plan',
      'plan': '# 계획\n\n${[for (var i = 0; i < 60; i++) '- 단계 $i ${'내용 ' * 10}'].join('\n')}',
      'options': [
        {'number': 1, 'label': 'Yes, and use auto mode'},
        {'number': 2, 'label': 'Yes, and auto-accept edits'},
        {'number': 3, 'label': 'Yes, manually approve edits'},
        {'number': 4, 'label': 'No, keep planning'},
        {'number': 5, 'label': 'Tell Claude what to change', 'input': true},
      ],
    },
  ),
  'menu' => PermissionRequest(
    sessionId: 's',
    requestId: id,
    kind: 'menu',
    createdAt: DateTime(2026, 1, 1, 0, 0, sec),
    input: {
      'title': '어떻게 할까요? ${'긴 제목 ' * 30}',
      'body': '본문 ' * 200,
      'more': '외 40개',
      'options': [
        for (var i = 1; i <= 60; i++) {'number': i, 'label': '옵션 $i ${'라벨 ' * 15}', 'description': '설명 ' * 20},
      ],
    },
  ),
  'trust' => PermissionRequest(
    sessionId: 's',
    requestId: id,
    kind: 'trust',
    createdAt: DateTime(2026, 1, 1, 0, 0, sec),
  ),
  _ => PermissionRequest(
    sessionId: 's',
    requestId: id,
    kind: 'tool',
    toolName: 'Bash',
    createdAt: DateTime(2026, 1, 1, 0, 0, sec),
    input: {'command': _long, 'description': '긴 설명 ' * 40},
    suggestions: [
      {
        'type': 'addRules',
        'rules': [
          for (var i = 0; i < 6; i++) {'toolName': 'Bash', 'ruleContent': 'echo$i:*'},
        ],
      },
      {'type': 'setMode', 'mode': 'acceptEdits'},
      {
        'type': 'addDirectories',
        'directories': ['/home/user/projects/app/${'deep/' * 20}', '/tmp'],
      },
    ],
  ),
};

const _primary = {'tool': '허용', 'question': '답하기', 'plan': '승인 · 자동 모드로 진행', 'menu': '취소 (Esc)', 'trust': '신뢰'};

Future<(List<String>, SessionView)> _pump(
  WidgetTester tester,
  _Device d,
  String agent,
  List<PermissionRequest> reqs, {
  bool term = false,
}) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 20);
    tester.view.viewPadding = const FakeViewPadding(top: 20);
  }
  addTearDown(tester.view.reset);
  final errors = <String>[];
  _old = FlutterError.onError;
  FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  final view = SessionView(conn: conn, sessionId: 's', embedded: !d.phone);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: d.phone ? view : Scaffold(body: view),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(
    SessionInfo.fromJson({
      'id': 's',
      'state': 'waiting',
      'running': true,
      'title': '아주 긴 세션 제목 ' * 6,
      'agent': agent,
      'chat': agent == 'codex' || !term,
      'bypass': true,
      'runningAgents': 2,
      'runningTasks': 1,
      'model': agent == 'codex' ? 'gpt-5-codex' : 'opus',
      'suggestion': '다음에 할 일을 제안하는 아주 긴 문장입니다 ' * 4,
    }),
  );
  for (final r in reqs) {
    ctl.addPending(r);
  }
  await tester.pump();
  await tester.pump();
  return (errors, view);
}

void Function(FlutterErrorDetails)? _old;

String? _check(WidgetTester tester, _Device d, Finder f, String what) {
  if (f.evaluate().isEmpty) return '$what not built';
  final r = tester.getRect(f.first);
  final hit = f.first.hitTestable().evaluate().isNotEmpty;
  if (r.top < 0 || r.bottom > d.visible + 0.5 || !hit) {
    return '$what at ${r.top.toStringAsFixed(0)}..${r.bottom.toStringAsFixed(0)} hit=$hit (visible ${d.visible})';
  }
  return null;
}

void main() {
  for (final agent in ['claude', 'codex']) {
    for (final d in _devices) {
      for (final kind in ['tool', 'question', 'plan', 'menu', 'trust', 'many']) {
        testWidgets('$agent $kind @ ${d.name}', (tester) async {
          final reqs = kind == 'many'
              ? [_req('tool', 'a', 1), _req('question', 'b', 2), _req('plan', 'c', 3), _req('menu', 'd', 4)]
              : [_req(kind, 'r', 1)];
          final (errors, _) = await _pump(tester, d, agent, reqs);
          final bad = <String>[
            ?_check(tester, d, find.byIcon(Icons.send_rounded), 'send'),
            ?_check(tester, d, find.text(_primary[kind == 'many' ? 'tool' : kind]!), 'primary'),
          ];
          if (kind == 'many') {
            final more = find.text('다른 요청 3개 더 보기');
            bad.addAll([?_check(tester, d, more, 'fold')]);
            if (more.evaluate().isNotEmpty) {
              await tester.tap(more);
              await tester.pump();
              bad.addAll([?_check(tester, d, find.byIcon(Icons.send_rounded), 'send after open')]);
              await tester.tap(find.text('접기'));
              await tester.pump();
            }
          }
          await tester.pumpWidget(const SizedBox());
          FlutterError.onError = _old;
          expect(errors.toSet(), isEmpty);
          expect(bad, isEmpty);
        });
      }
    }
  }

  for (final d in _devices) {
    testWidgets('terminal view with 2 pending @ ${d.name}', (tester) async {
      final (errors, _) = await _pump(tester, d, 'claude', [
        _req('tool', 'a', 1),
        _req('question', 'b', 2),
      ], term: true);
      final bad = [?_check(tester, d, find.text('허용'), 'primary')];
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      expect(errors.toSet(), isEmpty);
      expect(bad, isEmpty);
    });
  }

  // Landscape with the keyboard up has no room for a card beside the input
  // (see issue 3); it must still lay out without errors, Send in view.
  for (final d in const [
    _Device('844x390+kb200', Size(844, 390), inset: 200),
    _Device('320x568+kb253', Size(320, 568), inset: 253),
  ]) {
    for (final kind in ['tool', 'question', 'plan', 'menu', 'many']) {
      testWidgets('no errors: $kind @ ${d.name}', (tester) async {
        final reqs = kind == 'many'
            ? [_req('tool', 'a', 1), _req('question', 'b', 2), _req('plan', 'c', 3)]
            : [_req(kind, 'r', 1)];
        final (errors, _) = await _pump(tester, d, 'codex', reqs);
        final bad = [?_check(tester, d, find.byIcon(Icons.send_rounded), 'send')];
        await tester.pumpWidget(const SizedBox());
        FlutterError.onError = _old;
        expect(errors.toSet(), isEmpty);
        expect(bad, isEmpty);
      });
    }
  }

  testWidgets('a question is answered by tapping its options', (tester) async {
    const d = _Device('390x844', Size(390, 844));
    final (errors, _) = await _pump(tester, d, 'claude', [_req('question', 'q', 1)]);
    final first = find.textContaining('선택지 0 ').first;
    await tester.tap(first);
    await tester.pump();
    final icons = tester.widgetList<Icon>(find.byIcon(Icons.radio_button_checked)).length;
    await tester.tap(first);
    await tester.pump();
    final after = tester.widgetList<Icon>(find.byIcon(Icons.radio_button_checked)).length;
    await tester.pumpWidget(const SizedBox());
    FlutterError.onError = _old;
    expect(errors.toSet(), isEmpty);
    expect(icons, 1);
    expect(after, 0);
  });
}

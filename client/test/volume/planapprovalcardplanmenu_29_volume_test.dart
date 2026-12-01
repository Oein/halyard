// Plan approval card (_PlanMenu) with a 300-section plan on a 390x844 phone.
// The plan box keeps a fixed 280px however little room the card has, so the
// option buttons, the feedback field and cancel sit below the card's
// viewport; with the keyboard open the conversation Column overflows and the
// focused feedback field can stay behind the keyboard.
import 'package:flutter/foundation.dart';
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

const _hint = '고칠 점을 알려주면 Claude가 계획을 다시 씁니다';
const _kb = 336.0;

FlutterExceptionHandler? _oldOnError;

/// Puts the test binding's handler back before expect() can throw.
void _restore() => FlutterError.onError = _oldOnError;

Future<List<String>> _pump(WidgetTester tester, {double inset = 0}) async {
  debugIsDesktop = false;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  tester.view.viewInsets = FakeViewPadding(bottom: inset);
  tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
  tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  addTearDown(tester.view.reset);
  final errors = <String>[];
  _oldOnError = FlutterError.onError;
  FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
  final key = (await tester.runAsync(DhKeyPair.generate))!;
  final conn = _Conn(key);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: SessionView(conn: conn, sessionId: 's'),
    ),
  );
  final ctl = conn.controller('s');
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  final plan = [for (var i = 0; i < 300; i++) '## Step $i\n\n- do thing $i ${'and more ' * 20}'].join('\n\n');
  ctl.addEvents([
    TimelineEvent(seq: 1, kind: EventKind.toolUse, toolName: 'ExitPlanMode', input: {'plan': plan}),
  ]);
  ctl.addPending(_plan());
  await tester.pump();
  await tester.pump();
  return errors;
}

/// The control is laid out inside [top, bottom] and a tap there reaches it.
String? _visible(WidgetTester tester, Finder f, String name, double bottom) {
  if (f.evaluate().isEmpty) return '$name not built';
  final r = tester.getRect(f);
  if (r.bottom > bottom + 0.5) return '$name bottom=${r.bottom.toStringAsFixed(0)} > visible $bottom';
  if (f.hitTestable().evaluate().isEmpty) return '$name not hit-testable';
  return null;
}

void main() {
  testWidgets('plan card: every answer reachable without scrolling past a 280px plan @ phone', (tester) async {
    final errors = await _pump(tester);
    final problems = <String>[
      if (errors.any((e) => e.contains('overflowed'))) 'overflow: ${errors.toSet()}',
      for (final (f, n) in [
        (find.text('승인 · 자동 모드로 진행'), 'approve'),
        (find.text('계속 계획하기'), 'keep planning'),
        (find.widgetWithText(TextField, _hint), 'feedback field'),
        (find.text('취소 (Esc)'), 'cancel'),
      ])
        ?_visible(tester, f, n, 844 - 34),
    ];
    final card = tester.getRect(find.byType(PermissionCard));
    final vp = tester.getRect(
      find.ancestor(of: find.byType(PermissionCard), matching: find.byType(SingleChildScrollView)).first,
    );
    if (card.height > vp.height + 0.5) {
      problems.add(
        'card ${card.height.toStringAsFixed(0)}px tall in a ${vp.height.toStringAsFixed(0)}px viewport '
        '(plan box fixed at 280)',
      );
    }
    await tester.pumpWidget(const SizedBox());
    _restore();
    expect(problems, isEmpty);
  });

  testWidgets('plan card: tapping the feedback field and opening the keyboard keeps it above the keyboard @ phone', (
    tester,
  ) async {
    final errors = await _pump(tester);
    addTearDown(_restore);
    final field = find.widgetWithText(TextField, _hint);
    await tester.ensureVisible(field);
    await tester.pump();
    await tester.tap(field);
    await tester.pump();
    // The keyboard slides up.
    tester.view.viewInsets = const FakeViewPadding(bottom: _kb);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    final problems = <String>[
      if (errors.any((e) => e.contains('overflowed')))
        'overflow: ${errors.where((e) => e.contains('overflowed')).toSet()}',
      ?_visible(tester, field, 'feedback field', 844 - _kb),
      ?_visible(tester, find.descendant(of: field, matching: find.byTooltip('보내기')), 'send button', 844 - _kb),
    ];
    await tester.pumpWidget(const SizedBox());
    _restore();
    expect(problems, isEmpty);
  });

  testWidgets('plan card: no overflow with the keyboard already open @ phone', (tester) async {
    final errors = await _pump(tester, inset: _kb);
    final overflow = errors.where((e) => e.contains('overflowed')).toSet();
    final composer = find.byKey(const ValueKey('composer'));
    final problems = <String>[
      if (overflow.isNotEmpty) 'overflow: $overflow',
      if (composer.evaluate().isNotEmpty && tester.getRect(composer).bottom > 844 - _kb + 0.5)
        'composer bottom=${tester.getRect(composer).bottom.toStringAsFixed(0)} below keyboard top ${844 - _kb}',
    ];
    await tester.pumpWidget(const SizedBox());
    _restore();
    expect(problems, isEmpty);
  });
}

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/model_picker.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

const _list = [
  ModelChoice(id: 'default', name: 'Default', description: 'Opus 5.5', resolvedModel: 'claude-opus-5-5'),
  ModelChoice(id: 'opus', name: 'Opus', description: 'Most capable', resolvedModel: 'claude-opus-5-5'),
  ModelChoice(id: 'sonnet', name: 'Sonnet', description: 'Balanced', resolvedModel: 'claude-sonnet-5-5'),
  ModelChoice(id: 'claude-opus-4-1', name: 'Opus 4.1', resolvedModel: 'claude-opus-4-1', overflow: true),
  ModelChoice(id: 'claude-sonnet-4', name: 'Sonnet 4', resolvedModel: 'claude-sonnet-4', overflow: true),
];

Future<Future<String?>> _open(
  WidgetTester tester, {
  String current = 'opus',
  Future<List<ModelChoice>> Function()? load,
  List<ModelChoice> initial = const [],
  double width = 800,
  double scale = 1,
}) async {
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  late BuildContext ctx;
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      builder: (c, child) =>
          MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: Builder(
        builder: (c) {
          ctx = c;
          return const SizedBox();
        },
      ),
    ),
  );
  final result = showAppDialog<String>(
    context: ctx,
    builder: (_) => ModelPickerDialog(current: current, initial: initial, load: load),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return result;
}

bool _marked(WidgetTester tester, String id) =>
    tester.getSemantics(find.byKey(ValueKey('model:$id'))).flagsCollection.isSelected == ui.Tristate.isTrue;

void main() {
  test('current model matches an alias by its full id, once', () {
    expect(currentModelIndex(_list, 'opus'), 1);
    expect(currentModelIndex(_list, 'claude-opus-5-5'), 1);
    expect(currentModelIndex(_list, 'claude-opus-5-5[1m]'), 1);
    expect(currentModelIndex(_list, 'default'), 0);
    const long = [
      ModelChoice(id: 'sonnet', name: 'Sonnet', resolvedModel: 'claude-sonnet-5-5'),
      ModelChoice(id: 'sonnet[1m]', name: 'Sonnet 1M', resolvedModel: 'claude-sonnet-5-5[1m]'),
    ];
    expect(currentModelIndex(long, 'sonnet[1m]'), 1);
    expect(currentModelIndex(long, 'claude-sonnet-5-5[1m]'), 1);
    expect(currentModelIndex(long, 'claude-sonnet-5-5'), 0);
    expect(currentModelIndex(_list, ''), 0);
    expect(currentModelIndex(_list, 'claude-opus-4-1'), 3);
    expect(currentModelIndex(_list, 'nothing'), -1);
    expect(currentModelIndex(const [ModelChoice(id: 'opus', name: 'Opus')], 'claude-opus-5-5'), 0);
  });

  testWidgets('marks the current model and folds older ones', (tester) async {
    final handle = tester.ensureSemantics();
    await _open(tester, current: 'claude-opus-5-5[1m]', initial: _list);
    expect(find.text('현재'), findsOneWidget);
    expect(_marked(tester, 'opus'), isTrue);
    expect(_marked(tester, 'default'), isFalse);
    expect(find.text('이전 모델 2개'), findsOneWidget);
    expect(find.text('Opus 4.1'), findsNothing);
    await tester.tap(find.text('이전 모델 2개'));
    await tester.pump();
    expect(find.text('Opus 4.1'), findsOneWidget);
    expect(find.text('모델 ID 직접 입력'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('an older current model opens the fold', (tester) async {
    await _open(tester, current: 'claude-opus-4-1', initial: _list);
    expect(find.text('Opus 4.1'), findsOneWidget);
  });

  testWidgets('failure shows a notice with retry, fallback stays usable', (tester) async {
    var calls = 0;
    final result = await _open(
      tester,
      initial: const [ModelChoice(id: 'opus', name: 'Opus'), ModelChoice(id: 'sonnet', name: 'Sonnet')],
      load: () async {
        if (++calls == 1) throw Exception('timeout');
        return _list;
      },
    );
    expect(find.text('모델 목록을 불러오지 못했습니다. 기본 목록을 보여 줍니다.'), findsOneWidget);
    expect(find.text('Sonnet'), findsOneWidget);
    await tester.tap(find.text('다시 시도'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(calls, 2);
    expect(find.text('다시 시도'), findsNothing);
    expect(find.text('이전 모델 2개'), findsOneWidget);
    await tester.tap(find.text('Sonnet'));
    await tester.pumpAndSettle();
    expect(await result, 'sonnet');
  });

  testWidgets('loading keeps the list shown and usable', (tester) async {
    final done = Completer<List<ModelChoice>>();
    final result = await _open(tester, initial: _list, load: () => done.future);
    expect(find.text('모델 목록을 불러오는 중…'), findsOneWidget);
    await tester.tap(find.text('Sonnet'));
    await tester.pumpAndSettle();
    expect(await result, 'sonnet');
    done.complete(_list);
  });

  testWidgets('keyboard: arrows move, Enter picks, Esc closes', (tester) async {
    final result = await _open(tester, current: 'sonnet', initial: _list);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(await result, 'default');

    final closed = await _open(tester, initial: _list);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(await closed, isNull);
  });

  testWidgets('manual entry pops an empty id; close button closes', (tester) async {
    final result = await _open(tester, initial: _list);
    await tester.tap(find.text('모델 ID 직접 입력'));
    await tester.pumpAndSettle();
    expect(await result, '');
    final closed = await _open(tester, initial: _list);
    await tester.tap(find.byTooltip('닫기'));
    await tester.pumpAndSettle();
    expect(await closed, isNull);
  });

  testWidgets('360dp at 2x text does not overflow and rows are tall enough', (tester) async {
    await _open(tester, current: 'opus', initial: _list, width: 360, scale: 2);
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(const ValueKey('model:sonnet'))).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(find.byTooltip('닫기')).height, greaterThanOrEqualTo(40));
  });
}

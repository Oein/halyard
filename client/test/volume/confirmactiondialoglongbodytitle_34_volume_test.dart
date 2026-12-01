// confirmAction with a long dynamic title. The realistic case: a background
// job with no name, whose title falls back to its intent, the prompt it was
// asked to run (removeJob: '${job.title}을(를) 삭제할까요?'), or an upload
// conflict with a long file name ('$name이 이미 있습니다'). The dialog must
// not overflow, the body must stay readable, and both buttons must stay on
// screen and tappable on every device size.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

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

Future<List<String>> _pump(WidgetTester tester, _Device d, String title, String body) async {
  debugIsDesktop = !d.phone;
  addTearDown(() => debugIsDesktop = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = d.size;
  tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
  if (d.phone) {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  }
  addTearDown(tester.view.reset);
  final errors = <String>[];
  final old = FlutterError.onError;
  FlutterError.onError = (e) => errors.add(e.exceptionAsString().split('\n').first);
  addTearDown(() => FlutterError.onError = old);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => confirmAction(context, title: title, body: body, confirm: '삭제', destructive: true),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  FlutterError.onError = old;
  return errors;
}

// A background job started with a long prompt and no name: its title is the
// prompt.
final _job = BackgroundJob(
  id: 'j1',
  intent: List.generate(
    8,
    (i) =>
        'Step ${i + 1}: go through the payment service, migrate every handler to the new API '
        'and update the tests that cover it.',
  ).join(' '),
);

final _fileName = '${'quarterly_financial_report_final_revision_' * 5}v2.pdf';

void _check(WidgetTester tester, _Device d, List<String> errors, String body) {
  final bottom = d.size.height - d.inset;
  final out = <String>[];
  for (final label in ['취소', '삭제']) {
    final f = find.text(label);
    expect(f, findsOneWidget, reason: label);
    final r = tester.getRect(f);
    final hit = f.hitTestable().evaluate().isNotEmpty;
    if (r.bottom > bottom || r.top < 0 || !hit) out.add('$label (bottom=${r.bottom.toStringAsFixed(0)}, hit=$hit)');
  }
  final dialog = tester.getRect(find.byType(AlertDialog));
  final b = tester.getRect(find.text(body));
  // ignore: avoid_print
  print(
    '[${d.name}] dialog=${dialog.height.toStringAsFixed(0)} body=${b.height.toStringAsFixed(0)} '
    'errors=$errors out=$out',
  );
  expect(errors, isEmpty, reason: 'layout errors at ${d.name}');
  expect(out, isEmpty, reason: 'buttons off screen at ${d.name} (visible to $bottom)');
  expect(b.height, greaterThan(10), reason: 'body squeezed away at ${d.name}');
}

void main() {
  const jobBody = '백그라운드 세션을 멈추고 목록에서 지웁니다 (claude rm).';
  const fileBody = '서버의 파일을 올린 파일로 바꿀까요?';
  for (final d in _devices) {
    testWidgets('removeJob confirm with a prompt-long title stays usable @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, '${_job.title}을(를) 삭제할까요?', jobBody);
      _check(tester, d, errors, jobBody);
    });
    testWidgets('upload conflict confirm with a long file name stays usable @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, '$_fileName이 이미 있습니다', fileBody);
      _check(tester, d, errors, fileBody);
    });
  }
}

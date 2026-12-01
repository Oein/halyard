// A long error (an RPC failure that carries a tool's stderr, a stack trace)
// or a long session title in the "waiting for you" alert: the toast must stay
// a toast. It may not cover the screen, and its action must stay on screen
// and tappable on every device size.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

Future<void> _pump(WidgetTester tester, _Device d, void Function(BuildContext) show) async {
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
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(onPressed: () => show(context), child: const Text('go')),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('go'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 750));
}

void main() {
  // A failed server command reported through guard(): the server puts its
  // whole combined output in the error (clone, `cp -a`, `claude rm`).
  final error = [
    'RpcException(internal): git checkout failed: exit status 1',
    for (var i = 0; i < 40; i++)
      'error: Your local changes to the following files would be overwritten: src/module_$i/file.go',
  ].join('\n');

  for (final d in _devices) {
    testWidgets('a long error toast stays bounded @ ${d.name}', (tester) async {
      final errors = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = errors.add;
      await _pump(tester, d, (c) => showError(c, error));
      FlutterError.onError = old;
      expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));
      final bar = tester.getRect(find.byType(SnackBar));
      final screen = tester.view.physicalSize.height;
      expect(bar.height, lessThanOrEqualTo(screen * 0.4), reason: 'snack bar ${bar.height} tall on a $screen screen');
    });

    testWidgets('the alert toast keeps 열기 tappable with a long title @ ${d.name}', (tester) async {
      var opened = false;
      final title = '로그인 화면 리팩터링 ' * 120;
      final errors = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = errors.add;
      await _pump(
        tester,
        d,
        (c) => showToast(c, '$title에서 응답을 기다립니다', actionLabel: '열기', onAction: () => opened = true),
      );
      FlutterError.onError = old;
      expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));
      final action = find.text('열기');
      final r = tester.getRect(action);
      final size = tester.view.physicalSize;
      expect(r.top >= 0 && r.bottom <= size.height - d.inset, isTrue, reason: '열기 at $r');
      await tester.tap(action);
      await tester.pump();
      expect(opened, isTrue);
    });
  }
}

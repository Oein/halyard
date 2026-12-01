// A guard() failure whose message is long (an RPC error that carries a
// command's whole output) must stay a toast: bounded in height, and leaving
// the rest of the screen (header buttons, the composer's send button) usable
// while it shows for its 5 seconds.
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

void main() {
  final error = Exception(
    [
      'RpcException(internal): git worktree add failed: exit status 128',
      for (var i = 0; i < 60; i++) 'fatal: rpc error detail line $i: cannot lock ref refs/heads/feature-$i',
    ].join('\n'),
  );

  for (final d in _devices) {
    testWidgets('a long guard() error leaves the screen usable @ ${d.name}', (tester) async {
      debugIsDesktop = !d.phone;
      addTearDown(() => debugIsDesktop = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = d.size;
      tester.view.viewInsets = FakeViewPadding(bottom: d.inset);
      addTearDown(tester.view.reset);
      var header = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            appBar: AppBar(
              actions: [IconButton(key: const Key('header'), icon: const Icon(Icons.menu), onPressed: () => header++)],
            ),
            body: Builder(
              builder: (context) => Column(
                children: [
                  const Expanded(child: SizedBox()),
                  TextButton(
                    key: const Key('send'),
                    onPressed: () => guard<void>(context, () async => throw error),
                    child: const Text('send'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final errors = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = errors.add;
      await tester.tap(find.byKey(const Key('send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 750));
      FlutterError.onError = old;
      expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));

      final bar = tester.getRect(find.byType(SnackBar));
      final usable = d.size.height - d.inset;
      expect(bar.height, lessThanOrEqualTo(usable * 0.4), reason: 'snack bar $bar on a ${d.size} screen');

      // The header button must still take taps while the toast shows.
      final hit = tester.hitTestOnBinding(tester.getCenter(find.byKey(const Key('header'))));
      final header0 = header;
      await tester.tap(find.byKey(const Key('header')), warnIfMissed: false);
      await tester.pump();
      expect(header, header0 + 1, reason: 'header button covered by the toast at $bar; hit path ${hit.path.length}');
    });
  }
}

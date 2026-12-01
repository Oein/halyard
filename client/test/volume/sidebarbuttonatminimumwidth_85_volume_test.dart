// The sidebar's '새 세션' button at the minimum desktop sidebar width (200px, the drag clamp), with the
// Ctrl+N hint (Windows/Linux), at the default text scale and with OS large text: the centred Row must
// not overflow the button, and the shortcut hint must stay inside it.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/sidebar.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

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

void main() {
  late AppState state;

  Future<_Conn> conn(WidgetTester tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    state = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    return _Conn(key);
  }

  Widget app(ServerConn c, double width, double scale) => AppScope(
    state: state,
    child: MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: Sidebar(
                  conn: c,
                  selected: null,
                  onOpen: (_) {},
                  onNewSession: (_) {},
                  onNewScratch: () {},
                  onAddProject: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  for (final scale in [1.0, 1.15, 1.3]) {
    testWidgets('new-session button at 200px, text scale $scale: no overflow, Kbd hint inside the button', (
      tester,
    ) async {
      debugIsDesktop = true;
      addTearDown(() => debugIsDesktop = null);
      await tester.binding.setSurfaceSize(const Size(1000, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final c = await conn(tester);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        final where = d.toString().split('\n').where((l) => l.contains('lib/ui/')).take(1).join().trim();
        errors.add('${d.exceptionAsString().split('\n').first} @ $where');
      };
      Rect? btnRect, kbdRect;
      try {
        await tester.pumpWidget(app(c, 200, scale));
        await tester.pump();
        final btn = find.byType(FilledButton).first;
        final kbd = find.descendant(of: btn, matching: find.byType(Kbd));
        btnRect = tester.getRect(btn);
        if (kbd.evaluate().isNotEmpty) kbdRect = tester.getRect(kbd);
        await tester.pumpWidget(const SizedBox());
      } finally {
        FlutterError.onError = old;
      }
      // ignore: avoid_print
      print('scale $scale: button $btnRect, kbd $kbdRect, errors $errors');
      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'RenderFlex overflow at scale $scale');
      if (kbdRect != null) {
        expect(kbdRect.right, lessThanOrEqualTo(btnRect.right - 4), reason: 'Kbd hint past the button edge');
      }
    });
  }
}

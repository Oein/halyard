// The "@" file suggestions with deep paths, as fs.complete returns them for a
// Java or monorepo project: whole paths relative to the session folder. Each
// row must still let the file's name be read; a path cut at its end shows the
// same folders on every row and hides the one part that tells them apart.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/session_view.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

// A typical Gradle layout: 43 characters of folders before the file's own name.
const _dir = 'app/src/main/java/com/example/shop/checkout';
final paths = [for (var i = 0; i < 50; i++) '$_dir/PaymentHandler$i.java'];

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
    if (method == 'fs.complete')
      return [
        for (final p in paths) <String, dynamic>{'path': p, 'dir': false},
      ];
    return method.endsWith('.list') ? const [] : <String, dynamic>{};
  }
}

class Setup {
  const Setup(this.name, this.size, {this.keyboard = 0, this.desktop = false});
  final String name;
  final Size size;
  final double keyboard;
  final bool desktop;
}

const setups = [
  Setup('phone 390x844 +kb336', Size(390, 844), keyboard: 336),
  Setup('tablet 820x1180', Size(820, 1180)),
  Setup('desktop 1000x640', Size(1000, 640), desktop: true),
];

var _ids = 0;

void main() {
  // The app's own fonts, so widths are the real ones rather than the test
  // font's square glyphs.
  setUpAll(() async {
    for (final (family, files) in [
      ('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']),
      ('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']),
    ]) {
      final loader = FontLoader(family);
      for (final f in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
      }
      await loader.load();
    }
  });

  for (final s in setups) {
    testWidgets('@ suggestions with deep paths show each file name: ${s.name}', (tester) async {
      debugIsDesktop = s.desktop;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = s.size;
      tester.view.viewInsets = FakeViewPadding(bottom: s.keyboard);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      addTearDown(() {
        FlutterError.onError = old;
        debugIsDesktop = null;
        tester.view.reset();
      });
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _Conn(key);
      final id = 'at${_ids++}';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SessionView(conn: conn, sessionId: id, embedded: true),
          ),
        ),
      );
      conn.controller(id).updateInfo(SessionInfo.fromJson({'id': id, 'state': 'idle', 'title': 'session'}));
      await tester.pump();
      await tester.pump();
      final field = find.byType(TextField).last;
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, '@Payment');
      await tester.pump();
      await tester.pump();
      await tester.pump();

      // Every built suggestion row: the file's own name must be readable in
      // some text of the row that is not cut short.
      final unreadable = <String>[];
      var rows = 0;
      var widths = '';
      for (var i = 0; i < paths.length; i++) {
        final base = paths[i].split('/').last;
        final shown = find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().contains(base),
          skipOffstage: true,
        );
        if (shown.evaluate().isEmpty) continue;
        rows++;
        final readable = shown.evaluate().any((e) {
          final r = e.renderObject! as RenderParagraph;
          if (rows == 1) widths = '${r.size.width.toStringAsFixed(0)}px for ${r.text.toPlainText().length} chars';
          return !r.didExceedMaxLines;
        });
        if (!readable) unreadable.add(base);
      }
      // ignore: avoid_print
      print(
        'VOLUME [@ deep paths] ${s.name}: $rows rows built, ${unreadable.length} with the file name cut off ($widths)'
        '${errors.isEmpty ? '' : '; ERRORS ${errors.toSet().join(' | ')}'}',
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      FlutterError.onError = old;

      expect(rows, greaterThan(0), reason: 'no suggestion rows on ${s.name}');
      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'rows overflow on ${s.name}');
      expect(unreadable, isEmpty, reason: 'file names cut off by the path ellipsis on ${s.name}: $unreadable');
    });
  }
}

// AskUserQuestion option labels of ~150 characters: each option's full label
// must be readable somewhere (wrapping in the chip, or in its tooltip). A
// ChoiceChip renders its label on one line (softWrap false, fade overflow), so
// the rest of a long label is cut off with no way to read it.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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
}

const _devices = [
  _Device('390x844', Size(390, 844)),
  _Device('820x1180 tablet', Size(820, 1180)),
  _Device('1280x800 desktop', Size(1280, 800), phone: false),
  _Device('1000x640 desktop', Size(1000, 640), phone: false),
];

final _labels = [
  for (var o = 0; o < 3; o++)
    'Option $o: ${'migrate the users table to the new schema and keep a shadow copy for rollback ' * 2}'.substring(
      0,
      150,
    ),
];

PermissionRequest _question() => PermissionRequest(
  sessionId: 's',
  requestId: 'q1',
  kind: 'question',
  toolName: 'AskUserQuestion',
  input: {
    'questions': [
      {
        'question': 'Which approach should we take?',
        'header': 'Approach',
        'multiSelect': false,
        'options': [
          for (final (i, l) in _labels.indexed) {'label': l, 'description': 'Short desc $i'},
        ],
      },
    ],
  },
);

void Function(FlutterErrorDetails)? _old;

Future<List<String>> _pump(WidgetTester tester, _Device d, PermissionRequest req) async {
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
  ctl.updateInfo(SessionInfo.fromJson({'id': 's', 'state': 'waiting', 'running': true, 'title': 'T'}));
  ctl.addPending(req);
  await tester.pump();
  await tester.pump();
  return errors;
}

void main() {
  for (final d in _devices) {
    testWidgets('AskUserQuestion 150-char option labels are readable in full @ ${d.name}', (tester) async {
      final errors = await _pump(tester, d, _question());
      final cut = <String>[];
      for (final l in _labels) {
        final f = find.text(l);
        if (f.evaluate().isEmpty) {
          cut.add('not built: ${l.substring(0, 10)}');
          continue;
        }
        final para = tester.renderObject<RenderParagraph>(f.first);
        final full = para.getMaxIntrinsicWidth(double.infinity);
        final clipped = para.didExceedMaxLines || para.size.width + 0.5 < full;
        // The label may be shown in full through the tooltip instead.
        final tips = find
            .ancestor(of: f.first, matching: find.byType(Tooltip))
            .evaluate()
            .map((e) => e.widget as Tooltip);
        final inTip = tips.any((t) => (t.message ?? '').contains(l));
        if (clipped && !inTip) {
          cut.add(
            '${l.substring(0, 10)}: ${para.size.width.toStringAsFixed(0)}x${para.size.height.toStringAsFixed(0)} '
            'of ${full.toStringAsFixed(0)} wide, maxLines=${para.maxLines} softWrap=${para.softWrap} '
            'overflow=${para.overflow}',
          );
        }
      }
      await tester.pumpWidget(const SizedBox());
      FlutterError.onError = _old;
      // ignore: avoid_print
      print('[${d.name}] errors=${errors.toSet()} cut=$cut');
      expect(cut, isEmpty, reason: 'long option labels cut off with no way to read them @ ${d.name}');
    });
  }
}

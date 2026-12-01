// The add-project dialog's folder tab on a deep server path: the path bar
// must still show the folder the user is in (its last segment), not cut it
// off behind an end ellipsis.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/add_project_dialog.dart';
import 'package:remote_cl/ui/theme.dart';

class _FnConn extends ServerConn {
  _FnConn(DhKeyPair key, this.fn)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final dynamic Function(String method, Object? params) fn;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async =>
      fn(method, params);
}

const _dir = '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Work/Clients/Acme Corporation/CurrentFolder';
const _last = 'CurrentFolder';

dynamic _server(String method, Object? params) {
  if (method == 'github.status') return {'loggedIn': false};
  if (method == 'fs.list') {
    return {
      'path': _dir,
      'parent': '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Work/Clients/Acme Corporation',
      'entries': [
        for (var i = 0; i < 5; i++) {'name': 'sub-$i', 'dir': true, 'git': false},
      ],
    };
  }
  return method.endsWith('.list') ? const [] : {};
}

/// Whether [p] shows the whole of [_last] on screen: the paragraph holds it,
/// and either it is not cut, or the cut falls after it.
bool _showsLast(RenderParagraph p) {
  final text = p.text.toPlainText();
  final at = text.lastIndexOf(_last);
  if (at < 0) return false;
  if (!p.didExceedMaxLines) return true;
  // The last character that still fits before the ellipsis.
  final pos = p.getPositionForOffset(Offset(p.size.width - 1, p.size.height / 2));
  return pos.offset >= at + _last.length;
}

void main() {
  for (final (name, size) in [
    ('phone', const Size(390, 844)),
    ('tablet', const Size(820, 1180)),
    ('small desktop', const Size(1000, 640)),
    ('desktop', const Size(1280, 800)),
  ]) {
    testWidgets('folder tab path bar shows the current folder on $name', (tester) async {
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key, _server);
      conn.info = ServerInfo.fromJson({'projectsDir': _dir, 'home': '/Users/someone'});
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()),
      );
      showAddProjectDialog(nav.currentContext!, conn);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.tap(find.text('서버 폴더'));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('sub-0'), findsOneWidget, reason: 'the folder tab is open and listed');

      final screen = Offset.zero & size;
      final shown = <String>[];
      var visible = false;
      for (final e in find.byType(RichText).evaluate()) {
        final p = e.renderObject! as RenderParagraph;
        if (!p.attached || !p.hasSize) continue;
        final text = p.text.toPlainText();
        if (!text.contains(_last)) continue;
        final r = MatrixUtils.transformRect(p.getTransformTo(null), Offset.zero & p.size);
        if (!screen.overlaps(r)) continue;
        shown.add('"$text" exceeded=${p.didExceedMaxLines} width=${p.size.width.round()}');
        if (_showsLast(p)) visible = true;
      }
      expect(
        visible,
        isTrue,
        reason: 'on $name the path bar must keep the current folder "$_last" visible; saw: $shown',
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}

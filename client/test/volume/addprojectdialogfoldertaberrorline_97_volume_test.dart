// The folder tab of the add-project dialog when fs.list fails with a long
// message: a long typed or pasted path that does not exist, on a phone with
// its keyboard up and on desktops.
import 'dart:typed_data';

import 'package:flutter/material.dart';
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

const _projectsDir = '/Users/someone/projects';

dynamic _server(String method, Object? params) {
  if (method == 'github.status') return {'loggedIn': false};
  if (method == 'fs.list') {
    final path = (params as Map)['path'] as String;
    if (path != _projectsDir && path != '~') {
      // What Go's os.ReadDir says for a path that is not there.
      throw RpcException('internal', 'open $path: no such file or directory');
    }
    return {
      'path': _projectsDir,
      'parent': '/Users/someone',
      'entries': [
        for (var i = 0; i < 30; i++) {'name': 'folder-$i', 'dir': true, 'git': i.isEven},
      ],
    };
  }
  return method.endsWith('.list') ? const [] : {};
}

void main() {
  // A deep path that someone pastes: a monorepo package inside iCloud Drive.
  const deep =
      '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Work/Clients/Acme Corporation/Projects/'
      'acme-platform-monorepo/packages/frontend/apps/customer-portal/src/components/dashboard/widgets/charts';
  // Something long pasted into the path by mistake (a copied log line, a URL list...).
  final pasted = '/tmp/${'some-accidentally-pasted-text-' * 40}';
  for (final (name, size, keyboard) in [
    ('phone + keyboard', const Size(390, 844), 336.0),
    ('small phone + keyboard', const Size(375, 667), 291.0),
    ('phone', const Size(390, 844), 0.0),
    ('small desktop', const Size(1000, 640), 0.0),
  ]) {
    for (final (label, path) in [('deep path', deep), ('pasted text', pasted)]) {
      testWidgets('folder tab error with a $label on $name', (tester) async {
        await tester.binding.setSurfaceSize(size);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        addTearDown(tester.view.reset);
        final key = (await tester.runAsync(DhKeyPair.generate))!;
        final conn = _FnConn(key, _server);
        conn.info = ServerInfo.fromJson({'projectsDir': _projectsDir, 'home': '/Users/someone'});
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()),
        );
        showAddProjectDialog(nav.currentContext!, conn);
        await tester.pumpAndSettle();
        await tester.tap(find.text('서버 폴더'));
        await tester.pumpAndSettle();
        // Click the path bar to type one; submit a path that is not there.
        await tester.tap(find.text(_projectsDir));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), path);
        final errors = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        FlutterError.onError = old;

        final err = find.textContaining('no such file or directory');
        expect(err, findsOneWidget);
        final errRect = tester.getRect(err);
        final list = find.byType(ListView);
        final listH = list.evaluate().isEmpty ? 0.0 : tester.getSize(list).height;
        final add = find.text('이 폴더 추가');
        final visible = size.height - keyboard;
        final addRect = tester.getRect(add);
        // ignore: avoid_print
        print(
          '$name / $label: errors=$errors; error text ${errRect.height.round()}px tall; '
          'list ${listH.round()}px; add button ${addRect.top.round()}..${addRect.bottom.round()} (visible to $visible)',
        );
        expect(errors, isEmpty, reason: 'the long error overflows the folder tab');
        expect(addRect.bottom, lessThanOrEqualTo(visible));
        expect(tester.hitTestOnBinding(addRect.center).path.any((e) => e.target == tester.renderObject(add)), true);
        // The folder list is still usable: at least one row's height.
        expect(listH, greaterThanOrEqualTo(48), reason: 'the error squeezes the folder list away');
      });
    }
  }
}

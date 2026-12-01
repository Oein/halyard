// The add-project dialog's GitHub tab with the phone keyboard up (the search
// field autofocuses): the fixed rows must not overflow and the repository
// list must keep room for more than a row.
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
  _FnConn(DhKeyPair key)
    : super(
        profile: ServerProfile(serverId: 'x', name: 't', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    if (method == 'github.status') return {'loggedIn': true, 'login': 'someone-with-a-long-login-name'};
    if (method == 'github.owners') {
      return [
        {'login': 'someone-with-a-long-login-name', 'kind': 'user'},
      ];
    }
    if (method == 'github.repos') {
      final page = (params as Map)['page'] as int;
      return {
        'repos': [
          for (var i = 0; i < 100; i++)
            {
              'fullName': 'someone/repo-$page-$i',
              'name': 'repo-$page-$i',
              'owner': 'someone',
              'private': i.isEven,
              'description': 'description ' * 10,
              'language': 'Go',
              'updatedAt': '2026-11-03T01:52:21Z',
            },
        ],
        'more': page < 5,
      };
    }
    return method.endsWith('.list') ? const [] : {};
  }
}

void main() {
  for (final (name, size, keyboard) in [
    ('390x844 phone, 336 keyboard', const Size(390, 844), 336.0),
    ('375x667 phone, 291 keyboard', const Size(375, 667), 291.0),
    ('375x667 phone, 260 keyboard', const Size(375, 667), 260.0),
  ]) {
    testWidgets('GitHub tab with the keyboard up: $name', (tester) async {
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      conn.info = ServerInfo.fromJson({'projectsDir': '/home/someone/projects', 'home': '/home/someone'});

      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exceptionAsString().split('\n').first);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()),
      );
      showAddProjectDialog(nav.currentContext!, conn);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      FlutterError.onError = old;

      final visible = size.height - keyboard;
      final list = find.byType(ListView);
      final listH = list.evaluate().isEmpty ? 0.0 : tester.getSize(list.first).height;
      final check = tester.getRect(find.text('추가한 뒤 바로 새 세션 시작'));
      // ignore: avoid_print
      print('$name: errors=$errors list=${listH.round()} checkbox=${check.top.round()}..${check.bottom.round()}');

      expect(errors.where((e) => e.contains('overflowed')), isEmpty, reason: 'the dialog overflows: $errors');
      // At least two repository rows (~46 px each) to pick from.
      expect(listH, greaterThanOrEqualTo(100), reason: 'the repository list has only ${listH.round()} px');
      expect(check.bottom, lessThanOrEqualTo(visible));
      await tester.pumpWidget(const SizedBox());
    });
  }
}

// The add-project dialog's GitHub tab: the destination helper under the
// folder name field ('<projectsDir>/<name>') must keep the folder name, the
// part being edited, visible even with a long projects folder.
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
    if (method == 'github.status') return {'loggedIn': true, 'login': 'someone'};
    if (method == 'github.owners') {
      return [
        {'login': 'someone', 'kind': 'user'},
      ];
    }
    if (method == 'github.repos') {
      return {
        'repos': [
          for (final n in ['remote-cl', 'my-awesome-project-name'])
            {
              'fullName': 'someone/$n',
              'name': n,
              'owner': 'someone',
              'private': false,
              'description': 'd',
              'language': 'Go',
              'updatedAt': '2026-11-03T01:52:21Z',
            },
        ],
        'more': false,
      };
    }
    return method.endsWith('.list') ? const [] : {};
  }
}

Future<void> _loadFont(String family, List<String> files) async {
  final loader = FontLoader(family);
  for (final f in files) {
    final bytes = File('assets/fonts/$f').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

void main() {
  // Real Latin glyph widths (the test font draws every glyph as a square),
  // so the helper's width is what a device measures.
  setUpAll(() async {
    await _loadFont('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']);
    await _loadFont('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']);
  });
  for (final (name, size, keyboard, dir, repo) in [
    ('390x844 phone, ~/projects', const Size(390, 844), 0.0, '/home/someone/projects', 'remote-cl'),
    ('390x844 phone, ~/Developer/github', const Size(390, 844), 0.0, '/Users/someone/Developer/github', 'remote-cl'),
    (
      '390x844 phone, ~/projects, long repo',
      const Size(390, 844),
      0.0,
      '/home/someone/projects',
      'my-awesome-project-name',
    ),
    (
      '1280x800 desktop, iCloud folder',
      const Size(1280, 800),
      0.0,
      '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Projects',
      'my-awesome-project-name',
    ),
    (
      '390x844 phone, iCloud folder',
      const Size(390, 844),
      0.0,
      '/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Projects',
      'remote-cl',
    ),
  ]) {
    testWidgets('destination helper keeps the folder name: $name', (tester) async {
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final key = (await tester.runAsync(DhKeyPair.generate))!;
      final conn = _FnConn(key);
      final home = dir.startsWith('/Users') ? '/Users/someone' : '/home/someone';
      conn.info = ServerInfo.fromJson({'projectsDir': dir, 'home': home});

      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, theme: buildTheme(Brightness.dark), home: const Scaffold()),
      );
      showAddProjectDialog(nav.currentContext!, conn);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.tap(find.text('someone/$repo', findRichText: true).first);
      await tester.pump();

      final dest = '${dir.replaceFirst(home, '~')}/$repo';
      final helper = find.text(dest);
      expect(helper, findsOneWidget);
      final para = tester.renderObject<RenderParagraph>(
        find.descendant(of: helper, matching: find.byType(RichText)).first,
      );
      // ignore: avoid_print
      print('$name: helper width=${para.size.width.round()} exceeded=${para.didExceedMaxLines} text="$dest"');
      expect(
        para.didExceedMaxLines,
        isFalse,
        reason: 'the helper "$dest" is cut at its end in ${para.size.width.round()} px: the folder name is hidden',
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}

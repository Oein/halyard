import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/update_installer.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/updater.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/update.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

/// GitHub, as far as the updater sees it.
class _GitHub {
  _GitHub(this._http, this.file);
  final HttpServer _http;
  final Uint8List file;
  String tag = 'v0.9.0';
  String? digest;

  /// How many bytes each answer stops after; the whole file once empty.
  final cuts = <int>[];
  final ranges = <String?>[];
  bool honoursRanges = true;

  String get base => 'http://127.0.0.1:${_http.port}';

  static Future<_GitHub> start() async {
    final http = await HttpServer.bind('127.0.0.1', 0);
    final g = _GitHub(http, Uint8List.fromList(List.generate(300000, (i) => i * 7 % 251)));
    http.listen(g._answer);
    addTearDown(() => http.close(force: true));
    return g;
  }

  Future<void> _answer(HttpRequest q) async {
    if (q.uri.path == '/latest') {
      final hash = await Sha256().hash(file);
      final hex = [for (final b in hash.bytes) b.toRadixString(16).padLeft(2, '0')].join();
      q.response.write(jsonEncode(release(tag, base, file.length, digest ?? 'sha256:$hex')));
      return q.response.close();
    }
    final range = q.headers.value('range');
    ranges.add(range);
    var from = 0;
    if (range != null && honoursRanges) {
      from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      q.response.statusCode = 206;
    }
    q.response.contentLength = file.length - from;
    if (cuts.isEmpty) {
      q.response.add(Uint8List.sublistView(file, from));
      return q.response.close();
    }
    final cut = cuts.removeAt(0);
    final socket = await q.response.detachSocket();
    socket.add(Uint8List.sublistView(file, from, from + cut));
    await socket.flush();
    socket.destroy();
  }
}

Map<String, dynamic> release(String tag, String base, int size, String? digest) => {
  'tag_name': tag,
  'html_url': 'https://example.com/$tag',
  'assets': [
    for (final name in ['Halyard-0.9.0-Setup.exe', 'Halyard-0.9.0.dmg', 'Halyard-0.9.0.apk'])
      {'name': name, 'state': 'uploaded', 'size': size, 'digest': digest, 'browser_download_url': '$base/$name'},
  ],
};

void main() {
  test('versions compare by number', () {
    expect(newerVersion('0.8.10', '0.8.9'), isTrue);
    expect(newerVersion('1.0.0', '0.99.99'), isTrue);
    expect(newerVersion('0.8.9', '0.8.9'), isFalse);
    expect(newerVersion('0.8.9', '0.8.10'), isFalse);
    expect(newerVersion('0.9.0-beta', '0.8.0'), isFalse);
  });

  test('a release gives the file for the platform, only when it can be checked', () {
    final digest = 'sha256:${'a' * 64}';
    final r = AppRelease.fromJson(release('v0.9.0', 'https://x', 5, digest), '.dmg')!;
    expect((r.version, r.name, r.sha256), ('0.9.0', 'Halyard-0.9.0.dmg', 'a' * 64));
    expect(AppRelease.fromJson(release('v0.9.0', 'https://x', 5, digest), '-windows-x64.zip'), isNull);
    expect(AppRelease.fromJson(release('v0.9.0', 'https://x', 5, null), '.dmg'), isNull);
    expect(AppRelease.fromJson(release('nightly', 'https://x', 5, digest), '.dmg'), isNull);
    final bad = release('v0.9.0', 'https://x', 5, digest);
    ((bad['assets'] as List)[1] as Map)['name'] = '../evil.dmg';
    expect(AppRelease.fromJson(bad, '.dmg'), isNull);
  });

  group('against a server', () {
    late _GitHub github;
    late Directory dir;
    final installed = <(String, String)>[];

    Updater updater({String current = '0.8.0'}) => Updater(
      latest: Uri.parse('${github.base}/latest'),
      suffix: '.dmg',
      folder: () async => dir,
      install: (f, v) async => installed.add((f.uri.pathSegments.last, v)),
      downloadsItself: true,
      pause: (_) => Duration.zero,
    )..startForTest(current);

    setUp(() async {
      // The test binding answers every request with 400 otherwise.
      HttpOverrides.global = null;
      installed.clear();
      github = await _GitHub.start();
      dir = await Directory.systemTemp.createTemp('updater_test');
      addTearDown(() => dir.delete(recursive: true));
    });

    test('a download that breaks off goes on from there, and is installed', () async {
      github.cuts.addAll([100000, 50000]);
      File('${dir.path}/Halyard-0.8.9.dmg').writeAsStringSync('old');
      final u = updater();
      await u.check();
      expect(u.phase, UpdatePhase.available);
      expect(await u.download(), isTrue, reason: '${u.error}');
      expect(github.ranges, [null, 'bytes=100000-', 'bytes=150000-']);
      expect(File('${dir.path}/Halyard-0.9.0.dmg').readAsBytesSync(), github.file);
      expect(dir.listSync(), hasLength(1), reason: 'an older download goes');
      await u.install();
      expect(installed, [('Halyard-0.9.0.dmg', '0.9.0')]);

      // Asked again, and in the next run of the app: not downloaded again.
      await u.check();
      expect(u.phase, UpdatePhase.ready);
      final next = updater();
      await next.check();
      expect(await next.download(), isTrue);
      expect(github.ranges, hasLength(3));
    });

    test('a server without ranges starts over', () async {
      github
        ..honoursRanges = false
        ..cuts.add(100000);
      final u = updater();
      await u.check();
      expect(await u.download(), isTrue, reason: '${u.error}');
      expect(File('${dir.path}/Halyard-0.9.0.dmg').readAsBytesSync(), github.file);
    });

    test('a file that is not the release\'s is thrown away, never installed', () async {
      github.digest = 'sha256:${'0' * 64}';
      final u = updater();
      await u.check();
      expect(await u.download(), isFalse);
      expect(u.phase, UpdatePhase.available);
      expect(u.error, contains('다릅니다'));
      expect(dir.listSync(), isEmpty);
      await u.install();
      expect(installed, isEmpty);
    });

    test('one changed after it was downloaded is not installed', () async {
      final u = updater();
      await u.check();
      await u.download();
      File('${dir.path}/Halyard-0.9.0.dmg').writeAsBytesSync(Uint8List(github.file.length));
      await u.install();
      expect(installed, isEmpty);
      expect(u.phase, UpdatePhase.available);
    });

    test('up to date: nothing to do, and what the last update left goes', () async {
      File('${dir.path}/Halyard-0.9.0.dmg').writeAsStringSync('x');
      final u = updater(current: '0.9.0');
      await u.check();
      expect((u.phase, u.release, u.error), (UpdatePhase.none, null, null));
      expect(dir.listSync(), isEmpty);
    });

    test('a failed install that ran while the app was closed is told of once', () async {
      File('${dir.path}/update.log').writeAsBytesSync([0xef, 0xbb, 0xbf, ...utf8.encode('setup exited with 5\r\n')]);
      final u = updater();
      await u.readLog();
      expect(u.installFailure, 'setup exited with 5');
      final next = updater();
      await next.readLog();
      expect(next.installFailure, isNull);
    });
  });

  group('swapping the macOS bundle', () {
    late Directory dir, bundle;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('swap_test');
      addTearDown(() => dir.delete(recursive: true));
      bundle = Directory('${dir.path}/Halyard.app')..createSync();
      File('${bundle.path}/which').writeAsStringSync('old');
    });

    Future<void> swap({String version = '0.9.0', int ditto = 0}) => UpdateInstaller.swapMacBundle(
      dmg: File('${dir.path}/x.dmg'),
      bundle: bundle,
      version: '0.9.0',
      run: (command, args) async {
        if (command.endsWith('ditto')) {
          Directory(args.last).createSync();
          File('${args.last}/which').writeAsStringSync('new');
          return ProcessResult(0, ditto, '', 'disk full');
        }
        return ProcessResult(0, 0, command.endsWith('PlistBuddy') ? '$version\n' : '', '');
      },
    );
    String which() => File('${bundle.path}/which').readAsStringSync();
    List<String> left() => [for (final f in dir.listSync()) f.path.split('/').last]..sort();

    test('puts the new one in place and keeps the old until the restart', () async {
      await swap();
      expect(which(), 'new');
      expect(left(), ['.Halyard-old.app', 'Halyard.app']);
    });

    test('leaves the app as it was when copying fails or the version is wrong', () async {
      await expectLater(swap(ditto: 1), throwsA(isA<UpdateException>()));
      expect(which(), 'old');
      expect(left(), ['Halyard.app']);
      await expectLater(swap(version: '0.1.0'), throwsA(isA<UpdateException>()));
      expect(which(), 'old');
      expect(left(), ['Halyard.app']);
    });
  });

  testWidgets('settings show the update and turn looking for it off', (tester) async {
    final kv = _Mem();
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(kv), key)))!;
    app.updater
      ..phase = UpdatePhase.available
      ..release = AppRelease(
        version: '0.9.0',
        page: 'https://example.com',
        name: 'x.dmg',
        url: Uri.parse('https://example.com/x.dmg'),
        size: 5 << 20,
        sha256: '',
      );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark, palette: app.darkTheme.palette),
          home: Scaffold(body: UpdateSettings(app: app)),
        ),
      ),
    );
    expect(find.text('0.9.0 버전이 있습니다'), findsOneWidget);
    expect(find.text('업데이트'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(app.updater.auto, isFalse);
    expect((await tester.runAsync(() => AppState.forTest(AppStorage(kv), key)))!.updater.auto, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a downloaded update is announced once, and installed only after a yes', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(_Mem()), key)))!;
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark, palette: app.darkTheme.palette),
          home: const UpdateAnnouncer(child: Scaffold()),
        ),
      ),
    );
    final u = app.updater;
    u.release = AppRelease(
      version: '0.9.0',
      page: 'https://example.com',
      name: 'x.dmg',
      url: Uri.parse('https://example.com/x.dmg'),
      size: 5,
      sha256: '',
    );
    // On a desktop only once it is here.
    u.phase = UpdatePhase.available;
    u.setAuto(false);
    await tester.pump();
    expect(app.notices.entries, isEmpty);
    u.phase = UpdatePhase.ready;
    u.setAuto(false);
    u.setAuto(false);
    await tester.pumpAndSettle();
    expect(app.notices.entries, hasLength(1));
    await tester.tap(find.text('업데이트'));
    await tester.pumpAndSettle();
    expect(find.text('Halyard 0.9.0(으)로 업데이트할까요?'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(u.phase, UpdatePhase.ready);
    await tester.pump(const Duration(seconds: 10));
  });
}

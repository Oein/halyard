// Updates of the app itself, from the repository's GitHub releases: looks
// for a newer one now and then, downloads this platform's file, checks it
// against the SHA-256 GitHub gives for it, and has it installed when the
// user says so (platform/update_installer.dart).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:path_provider/path_provider.dart';

import '../core/transfer.dart';
import '../platform/background_transfer.dart';
import '../platform/os.dart';
import '../platform/update_installer.dart';

/// A release's file for this platform.
class AppRelease {
  const AppRelease({
    required this.version,
    required this.page,
    required this.name,
    required this.url,
    required this.size,
    required this.sha256,
  });

  final String version;

  /// The release's page, for reading about it or installing it by hand.
  final String page;
  final String name;
  final Uri url;
  final int size;
  final String sha256;

  /// The release GitHub's API describes as [j]. Null when it has no file
  /// ending in [suffix], or none that can be checked: a release still being
  /// put together, or one without this platform.
  static AppRelease? fromJson(Map<String, dynamic> j, String suffix) {
    final version = '${j['tag_name']}'.replaceFirst(RegExp('^v'), '');
    if (parseVersion(version) == null) return null;
    for (final a in (j['assets'] as List? ?? const []).cast<Map<String, dynamic>>()) {
      final name = '${a['name']}';
      final digest = RegExp(r'^sha256:([0-9a-f]{64})$').firstMatch('${a['digest']}')?.group(1);
      final url = Uri.tryParse('${a['browser_download_url']}');
      // The name becomes a file's: nothing that leads out of its folder.
      if (!name.endsWith(suffix) || !RegExp(r'^[\w.-]+$').hasMatch(name)) continue;
      if (digest == null || url == null || a['state'] != 'uploaded') continue;
      return AppRelease(
        version: version,
        page: '${j['html_url']}',
        name: name,
        url: url,
        size: a['size'] as int,
        sha256: digest,
      );
    }
    return null;
  }
}

/// "0.8.54" as its numbers; null for anything else.
List<int>? parseVersion(String v) {
  final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)$').firstMatch(v);
  return m == null ? null : [for (var i = 1; i <= 3; i++) int.parse(m.group(i)!)];
}

/// Whether version [a] is newer than [b]; false when either is not one.
bool newerVersion(String a, String b) {
  final x = parseVersion(a), y = parseVersion(b);
  if (x == null || y == null) return false;
  for (var i = 0; i < 3; i++) {
    if (x[i] != y[i]) return x[i] > y[i];
  }
  return false;
}

enum UpdatePhase { none, checking, available, downloading, ready, installing }

class Updater extends ChangeNotifier {
  Updater({
    Uri? latest,
    String? suffix,
    Future<Directory> Function()? folder,
    Future<void> Function(File file, String version)? install,
    bool? downloadsItself,
    Duration Function(int failures)? pause,
  }) : _latest = latest ?? Uri.parse('https://api.github.com/repos/Oein/halyard/releases/latest'),
       _suffix = suffix,
       _folder = folder ?? _cacheFolder,
       _install = install ?? UpdateInstaller.install,
       downloadsItself = downloadsItself ?? !Os.isAndroid,
       _pause = pause ?? ((failures) => Duration(seconds: 2 << failures.clamp(0, 4)));

  final Uri _latest;
  final String? _suffix;
  final Future<Directory> Function() _folder;
  final Future<void> Function(File file, String version) _install;
  final Duration Function(int failures) _pause;

  /// Whether an update found by itself is downloaded right away. A phone
  /// may be on mobile data, so there it waits for a tap.
  final bool downloadsItself;

  static Future<Directory> _cacheFolder() async =>
      Directory('${(await getApplicationCacheDirectory()).path}${Os.pathSeparator}updates');

  static const _every = Duration(hours: 6);

  /// How many times in a row a download may break off without getting any
  /// further.
  static const _maxFailures = 8;
  static const _stall = Duration(seconds: 30);

  /// Looks for updates without being asked.
  bool auto = true;

  /// The version that runs; empty until [start].
  String current = '';
  UpdatePhase phase = UpdatePhase.none;
  AppRelease? release;
  final progress = ValueNotifier<TransferProgress?>(null);

  /// What went wrong last; null once something went well.
  String? error;

  /// When it was last found out what the newest release is.
  DateTime? checkedAt;
  DateTime? _triedAt;
  File? _file;
  Timer? _timer;

  /// Whether this build updates itself: not a debug build, nor one for a
  /// platform the app cannot install itself on.
  bool get enabled => current.isNotEmpty;

  /// Starts looking, for the app of version [version].
  void start(String version) {
    if (!UpdateInstaller.supported || kDebugMode || parseVersion(version) == null) return;
    current = version;
    // Often, as a computer that slept has its timers late; most of the
    // time it is not due.
    _timer = Timer.periodic(const Duration(minutes: 30), (_) => checkIfDue());
    unawaited(readLog().whenComplete(checkIfDue));
  }

  /// Why the last install, which ran while the app was closed (Windows),
  /// failed; null when it did not.
  String? installFailure;

  @visibleForTesting
  Future<void> readLog() async {
    try {
      final log = File('${(await _folder()).path}${Os.pathSeparator}${UpdateInstaller.logName}');
      if (!await log.exists()) return;
      final said = utf8.decode(await log.readAsBytes(), allowMalformed: true).replaceFirst('\uFEFF', '').trim();
      await log.delete();
      if (said == 'ok') return;
      installFailure = said;
      notifyListeners();
    } catch (e) {
      debugPrint('updates: $e');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    progress.dispose();
    super.dispose();
  }

  void setAuto(bool on) {
    auto = on;
    notifyListeners();
    checkIfDue();
  }

  bool get _busy => const {UpdatePhase.checking, UpdatePhase.downloading, UpdatePhase.installing}.contains(phase);

  void checkIfDue() {
    final tried = _triedAt;
    if (!enabled || !auto || _busy) return;
    if (tried != null && DateTime.now().difference(tried) < _every) return;
    unawaited(() async {
      await check();
      if (auto && downloadsItself && phase == UpdatePhase.available) await download();
    }());
  }

  void _to(UpdatePhase p, {String? error}) {
    phase = p;
    this.error = error;
    notifyListeners();
  }

  /// Asks GitHub for the newest release. What went wrong is in [error].
  Future<void> check() async {
    if (!enabled || _busy) return;
    final before = phase;
    _triedAt = DateTime.now();
    _to(UpdatePhase.checking);
    final client = HttpClient()..connectionTimeout = _stall;
    try {
      final req = await client.getUrl(_latest);
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(_stall);
      final body = await res.transform(utf8.decoder).join().timeout(_stall);
      if (res.statusCode != 200) throw UpdateException('GitHub가 ${res.statusCode}(으)로 답했습니다');
      final found = AppRelease.fromJson(
        jsonDecode(body) as Map<String, dynamic>,
        _suffix ?? UpdateInstaller.assetSuffix,
      );
      checkedAt = DateTime.now();
      if (found == null || !newerVersion(found.version, current)) {
        release = null;
        _file = null;
        await _sweep();
        _to(UpdatePhase.none);
      } else {
        final same = found.sha256 == release?.sha256;
        release = found;
        _to(same && before == UpdatePhase.ready ? before : UpdatePhase.available);
      }
    } catch (e) {
      _to(before, error: '업데이트를 확인하지 못했습니다: ${_say(e)}');
    } finally {
      client.close(force: true);
    }
  }

  static String _say(Object e) => switch (e) {
    UpdateException() => e.message,
    TimeoutException() => '응답이 없습니다',
    SocketException() || HttpException() || HandshakeException() => '인터넷 연결을 확인하세요',
    PlatformException() => e.message ?? e.code,
    _ => '$e',
  };

  /// Removes what earlier updates left, but for files called [keep].
  Future<void> _sweep([Set<String> keep = const {}]) async {
    try {
      final dir = await _folder();
      if (!await dir.exists()) return;
      await for (final f in dir.list()) {
        if (!keep.contains(f.uri.pathSegments.lastWhere((s) => s.isNotEmpty))) await f.delete(recursive: true);
      }
    } catch (e) {
      debugPrint('updates: $e');
    }
  }

  /// Downloads [release], going on from what an earlier try got. True once
  /// it is here and is what GitHub says it is.
  Future<bool> download() async {
    final r = release;
    if (r == null || _busy) return false;
    if (phase == UpdatePhase.ready) return true;
    progress.value = null;
    _to(UpdatePhase.downloading);
    final background = BackgroundTransfer.start('Halyard ${r.version} 내려받는 중', size: r.size);
    try {
      final dir = await (await _folder()).create(recursive: true);
      final file = File('${dir.path}${Os.pathSeparator}${r.name}');
      final part = File('${file.path}.part');
      await _sweep({r.name, '${r.name}.part'});
      if (!await file.exists() || !await _matches(file, r)) {
        await _fetch(r, part, (at) {
          progress.value = at;
          background?.update(at);
        });
        if (!await _matches(part, r)) {
          await part.delete();
          throw const UpdateException('받은 파일이 릴리스의 파일과 다릅니다');
        }
        if (await file.exists()) await file.delete();
        await part.rename(file.path);
      }
      _file = file;
      _to(UpdatePhase.ready);
      await background?.end(title: 'Halyard ${r.version}', body: '업데이트를 내려받았습니다. 앱을 열어 설치하세요.');
      return true;
    } catch (e) {
      _to(UpdatePhase.available, error: '업데이트를 내려받지 못했습니다: ${_say(e)}');
      await background?.end(title: 'Halyard ${r.version}', body: '업데이트를 내려받지 못했습니다.');
      return false;
    }
  }

  static Future<bool> _matches(File f, AppRelease r) async {
    if (await f.length() != r.size) return false;
    final sink = Sha256().newHashSink();
    await for (final chunk in f.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final hash = await sink.hash();
    return [for (final b in hash.bytes) b.toRadixString(16).padLeft(2, '0')].join() == r.sha256;
  }

  Future<void> _fetch(AppRelease r, File part, void Function(TransferProgress) tell) async {
    final meter = TransferMeter();
    for (var failures = 0; ;) {
      var have = await part.exists() ? await part.length() : 0;
      if (have > r.size) {
        await part.delete();
        have = 0;
      }
      if (have == r.size) return;
      final from = have;
      meter.resumed(have);
      final client = HttpClient()..connectionTimeout = _stall;
      IOSink? out;
      try {
        final req = await client.getUrl(r.url);
        if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
        final res = await req.close().timeout(_stall);
        if (res.statusCode != 200 && res.statusCode != 206) {
          throw UpdateException('서버가 ${res.statusCode}(으)로 답했습니다');
        }
        // All of it again, from a server that does not do ranges.
        if (res.statusCode == 200) have = 0;
        out = part.openWrite(mode: have == 0 ? FileMode.write : FileMode.append);
        await out.addStream(
          res.timeout(_stall).map((chunk) {
            have += chunk.length;
            if (have > r.size) throw const UpdateException('파일이 릴리스에 적힌 것보다 큽니다');
            tell(meter.at(have, r.size));
            return chunk;
          }),
        );
        await out.close();
        if (have == r.size) return;
        throw const HttpException('ended early');
      } on UpdateException {
        rethrow;
      } on FileSystemException {
        // No room: trying again does not help.
        rethrow;
      } catch (_) {
        failures = have > from ? 1 : failures + 1;
        if (failures >= _maxFailures) rethrow;
        tell(meter.held());
      } finally {
        client.close(force: true);
        try {
          await out?.close();
        } catch (_) {}
      }
      await Future<void>.delayed(_pause(failures));
    }
  }

  /// Installs what was downloaded: a desktop app quits here and comes back
  /// as the new version.
  Future<void> install() async {
    final r = release, file = _file;
    if (r == null || file == null || phase != UpdatePhase.ready) return;
    _to(UpdatePhase.installing);
    try {
      // The system may have cleared the caches since.
      if (!await file.exists() || !await _matches(file, r)) {
        _file = null;
        _to(UpdatePhase.available, error: '내려받은 업데이트가 지워졌습니다. 다시 내려받으세요.');
        return;
      }
      await _install(file, r.version);
      _to(UpdatePhase.ready);
    } catch (e) {
      _to(UpdatePhase.ready, error: _say(e));
    }
  }

  @visibleForTesting
  void startForTest(String version) => current = version;
}

// The rcld bundled with the macOS app, run on this computer so the app
// can use it like any paired server, without a tunnel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/models.dart';

abstract final class LocalServer {
  static bool get supported => Platform.isMacOS;

  static String get _home => Platform.environment['HOME'] ?? '';
  static String get _root => [_home, 'Library', 'Application Support', 'remote-cl', 'rcld'].join('/');

  /// The rcld binary in the app bundle: `Contents/Resources/rcld-darwin-<arch>`.
  static String get binary {
    final contents = File(Platform.resolvedExecutable).parent.parent.path;
    final arch = Platform.version.contains('arm64') ? 'arm64' : 'amd64';
    return [contents, 'Resources', 'rcld-darwin-$arch'].join('/');
  }

  static Map<String, String> get _env {
    // An app opened from Finder gets a bare PATH; claude, git and gh
    // usually live in one of these.
    final path = [
      [_home, '.local', 'bin'].join('/'),
      [_home, '.claude', 'local'].join('/'),
      '/opt/homebrew/bin',
      '/usr/local/bin',
      Platform.environment['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin',
    ].join(':');
    return {
      'RCLD_CONFIG_DIR': [_root, 'config'].join('/'),
      'RCLD_DATA_DIR': [_root, 'data'].join('/'),
      'PATH': path,
    };
  }

  static Future<ProcessResult> _rcld(List<String> args) =>
      Process.run(binary, args, environment: _env).timeout(const Duration(seconds: 15));

  static Future<bool> running() async {
    try {
      return (await _rcld(['status'])).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Starts rcld unless it is already up. It keeps running after the app
  /// quits, so sessions survive.
  static Future<void> ensureRunning() async {
    if (!supported || await running()) return;
    if (!File(binary).existsSync()) throw const LocalServerException('이 빌드에는 rcld가 들어 있지 않습니다.');
    await _writeConfig();
    final log = [_root, 'rcld.log'].join('/');
    // A login shell picks up the PATH from the user's profile as well.
    final shell = Platform.environment['SHELL'] ?? '/bin/zsh';
    await Process.start(
      shell,
      ['-lc', r'exec "$0" serve >>"$1" 2>&1', binary, log],
      environment: _env,
      mode: ProcessStartMode.detached,
    );
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (await running()) return;
    }
    throw LocalServerException('rcld가 시작되지 않았습니다. $log를 확인하세요.');
  }

  /// Loopback only, on a port picked once and kept.
  static Future<void> _writeConfig() async {
    final f = File([_root, 'config', 'config.json'].join('/'));
    if (f.existsSync()) return;
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    await f.parent.create(recursive: true);
    await f.writeAsString(
      jsonEncode({
        'listenAddr': '127.0.0.1:$port',
        'tunnel': {'mode': 'none'},
      }),
    );
  }

  /// Starts rcld and returns a fresh pairing link for it.
  static Future<PairLink> start() async {
    await ensureRunning();
    final r = await _rcld(['pair', '-link']);
    if (r.exitCode != 0) throw LocalServerException('${r.stderr}'.trim());
    return PairLink.parse('${r.stdout}'.trim());
  }
}

class LocalServerException implements Exception {
  const LocalServerException(this.message);
  final String message;
  @override
  String toString() => message;
}

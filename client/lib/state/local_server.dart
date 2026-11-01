// The rcld bundled with the macOS app, run on this computer so the app
// can use it like any paired server, without a tunnel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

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

  static Future<void>? _starting;

  /// Starts rcld unless it is already up. It keeps running after the app
  /// quits, so sessions survive.
  static Future<void> ensureRunning() => _starting ??= _ensureRunning().whenComplete(() => _starting = null);

  static Future<void> _ensureRunning() async {
    if (!supported) return;
    if (!File(binary).existsSync()) throw const LocalServerException('이 빌드에는 rcld가 들어 있지 않습니다.');
    final was = await _listenAddr();
    final fixed = await _writeConfig();
    if (await running()) {
      if (!fixed) return;
      // It runs with the old settings; start it again with the new ones.
      if (was != null) await _stop(was);
    }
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

  static Timer? _watch;

  /// Keeps rcld up while the app is open: if it stops (it crashed, or was
  /// killed), it is started again within a few seconds.
  static void watch() {
    if (!supported || _watch != null) return;
    _watch = Timer.periodic(const Duration(seconds: 5), (_) => _check());
    unawaited(ensureRunning().catchError((Object e) => debugPrint('local rcld: $e')));
  }

  static void unwatch() {
    _watch?.cancel();
    _watch = null;
  }

  static Future<void> _check() async {
    if (_starting != null || await _listening()) return;
    try {
      await ensureRunning();
    } catch (e) {
      debugPrint('local rcld: $e');
    }
  }

  /// Whether something accepts connections on rcld's port; cheaper than
  /// running `rcld status` every few seconds.
  static Future<bool> _listening() async {
    try {
      final addr = _dialable((await _listenAddr())!);
      final i = addr.lastIndexOf(':');
      final s = await Socket.connect(
        addr.substring(0, i),
        int.parse(addr.substring(i + 1)),
        timeout: const Duration(seconds: 1),
      );
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> _listenAddr() async {
    try {
      final cfg = jsonDecode(await _config.readAsString()) as Map<String, dynamic>;
      final addr = cfg['listenAddr'] as String?;
      return addr == null || addr.isEmpty ? null : addr;
    } catch (_) {
      return null;
    }
  }

  /// Where the local rcld listens, from its config file. The app dials this
  /// rather than the address saved when it paired, which can be stale.
  static Future<String?> url() async {
    if (!supported) return null;
    final addr = await _listenAddr();
    return addr == null ? null : 'http://${_dialable(addr)}';
  }

  /// rcld listening on every interface is reached on loopback from here.
  static String _dialable(String addr) => addr.startsWith('0.0.0.0:') ? '127.0.0.1:${addr.substring(8)}' : addr;

  static File get _config => File([_root, 'config', 'config.json'].join('/'));

  /// How other devices reach the local rcld, from its config: not at all
  /// (loopback, no tunnel), on this network (direct, on every interface),
  /// or over the internet (a cloudflared quick tunnel).
  static Future<LocalShare> share() async {
    final mode = (await _readConfig())['tunnel'];
    return switch (mode is Map ? mode['mode'] : null) {
      'direct' => LocalShare.network,
      'quick' => LocalShare.internet,
      _ => LocalShare.off,
    };
  }

  /// Changes how other devices reach the local rcld, and restarts it if
  /// that changed anything. [rendezvous] is put in the config for a quick
  /// tunnel when it has none, so devices can follow the tunnel as it moves.
  static Future<void> setShare(LocalShare mode, {String? rendezvous}) async {
    if (mode == LocalShare.internet && cloudflared() == null) {
      throw const LocalServerException('cloudflared가 필요합니다. 터미널에서 brew install cloudflared로 설치하세요.');
    }
    final was = await _listenAddr();
    if (!await _writeConfig(mode: mode, rendezvous: rendezvous)) return;
    if (was != null && await running()) await _stop(was);
    await ensureRunning();
  }

  /// cloudflared in one of the places rcld looks (its PATH, below).
  static String? cloudflared() {
    for (final dir in _env['PATH']!.split(':')) {
      final f = File([dir, 'cloudflared'].join('/'));
      if (dir.isNotEmpty && f.existsSync()) return f.path;
    }
    return null;
  }

  /// This Mac's address on the local network, preferring Wi-Fi/Ethernet
  /// (en*) and private ranges.
  static Future<String?> lanAddress() async {
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    int rank(NetworkInterface i, InternetAddress a) {
      final b = a.rawAddress;
      final private = b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] < 32) || (b[0] == 192 && b[1] == 168);
      return (i.name.startsWith('en') ? 0 : 2) + (private ? 0 : 1);
    }

    (int, String)? best;
    for (final i in ifs) {
      for (final a in i.addresses) {
        if (a.isLoopback || a.isLinkLocal) continue;
        final r = rank(i, a);
        if (best == null || r < best.$1) best = (r, a.address);
      }
    }
    return best?.$2;
  }

  static Future<Map<String, dynamic>> _readConfig() async {
    try {
      return jsonDecode(await _config.readAsString()) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  /// Keeps the config in the shape [mode] needs (by default, the one it is
  /// in), on a port picked once and kept: loopback for off and internet,
  /// every interface plus this Mac's current address for the network.
  /// A config rcld wrote with its own defaults (a quick tunnel, before the
  /// app wrote one) is set to off. Returns whether the file changed.
  static Future<bool> _writeConfig({LocalShare? mode, String? rendezvous}) async {
    final f = _config;
    final cfg = await _readConfig();
    final before = jsonEncode(cfg);
    final tunnel = cfg['tunnel'] is Map ? Map<String, dynamic>.from(cfg['tunnel'] as Map) : <String, dynamic>{};
    final addr = cfg['listenAddr'] as String? ?? '';
    // rcld's own default config has a quick tunnel on 127.0.0.1:7878; the
    // app always picks its own port, so that one is not a choice.
    final ours = RegExp(r'^(127\.0\.0\.1|0\.0\.0\.0):\d+$').hasMatch(addr) && addr != '127.0.0.1:7878';
    mode ??= ours ? await share() : LocalShare.off;
    var port = ours ? addr.substring(addr.lastIndexOf(':') + 1) : null;
    if (port == null) {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      port = '${s.port}';
      await s.close();
    }
    switch (mode) {
      case LocalShare.off:
        cfg['listenAddr'] = '127.0.0.1:$port';
        tunnel['mode'] = 'none';
      case LocalShare.network:
        final ip = await lanAddress();
        if (ip == null) throw const LocalServerException('이 Mac이 네트워크에 연결되어 있지 않습니다.');
        cfg['listenAddr'] = '0.0.0.0:$port';
        tunnel['mode'] = 'direct';
        tunnel['hostname'] = '$ip:$port';
      case LocalShare.internet:
        cfg['listenAddr'] = '127.0.0.1:$port';
        tunnel['mode'] = 'quick';
        final r = cfg['rendezvous'] is Map ? Map<String, dynamic>.from(cfg['rendezvous'] as Map) : <String, dynamic>{};
        if ((r['url'] as String? ?? '').isEmpty && rendezvous != null && rendezvous.isNotEmpty) {
          cfg['rendezvous'] = {...r, 'url': rendezvous};
        }
    }
    if (mode != LocalShare.network) tunnel.remove('hostname');
    cfg['tunnel'] = tunnel;
    if (jsonEncode(cfg) == before) return false;
    await f.parent.create(recursive: true);
    await f.writeAsString('${const JsonEncoder.withIndent('  ').convert(cfg)}\n');
    return true;
  }

  /// Stops the running rcld: the process listening on addr, if that is
  /// rcld (lsof shows the bundled binary as `rcld-darwin-<arch>`).
  static Future<void> _stop(String addr) async {
    final port = addr.substring(addr.lastIndexOf(':') + 1);
    final r = await Process.run('/usr/sbin/lsof', ['-nP', '-iTCP:$port', '-sTCP:LISTEN', '-Fpc']);
    // Fields come one per line: p<pid>, then c<command>.
    String? pid;
    for (final line in '${r.stdout}'.split('\n')) {
      if (line.startsWith('p')) pid = line.substring(1);
      if (line.startsWith('c') && line.substring(1).startsWith('rcld') && pid != null) {
        Process.killPid(int.parse(pid));
      }
    }
    for (var i = 0; i < 40 && await running(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Starts rcld and returns a fresh pairing link for it.
  static Future<PairLink> start() async {
    await ensureRunning();
    final r = await _rcld(['pair', '-link']);
    if (r.exitCode != 0) throw LocalServerException('${r.stderr}'.trim());
    return PairLink.parse('${r.stdout}'.trim());
  }
}

enum LocalShare { off, network, internet }

class LocalServerException implements Exception {
  const LocalServerException(this.message);
  final String message;
  @override
  String toString() => message;
}

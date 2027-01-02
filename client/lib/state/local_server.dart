// The sailboat bundled with the desktop apps (macOS, Windows), run on this
// computer so the app can use it like any paired server, without a tunnel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/models.dart';
import 'local_agent.dart';

abstract final class LocalServer {
  static bool get supported => !kIsWeb && (Platform.isMacOS || Platform.isWindows);

  static bool get _win => Platform.isWindows;
  static String get _sep => _win ? r'\' : '/';

  /// What the app calls this computer: "이 Mac", "이 PC".
  static String get thisComputer => _win ? '이 PC' : '이 Mac';

  static String get _home => Platform.environment[_win ? 'USERPROFILE' : 'HOME'] ?? '';
  /// A folder to keep the config in instead (tests).
  @visibleForTesting
  static String? rootForTesting;

  static String get _root => rootForTesting ?? _root0;

  static String get _root0 => _win
      ? [
          Platform.environment['LOCALAPPDATA'] ?? [_home, 'AppData', 'Local'].join(_sep),
          'remote-cl',
          'rcld',
        ].join(_sep)
      : [_home, 'Library', 'Application Support', 'remote-cl', 'rcld'].join('/');

  /// The sailboat binary in the app: `Contents/Resources/sailboat-darwin-<arch>` in
  /// the macOS bundle, `sailboat.exe` beside Halyard.exe on Windows.
  static String get binary {
    if (_win) return [File(Platform.resolvedExecutable).parent.path, 'sailboat.exe'].join(_sep);
    final contents = File(Platform.resolvedExecutable).parent.parent.path;
    final arch = Platform.version.contains('arm64') ? 'arm64' : 'amd64';
    return [contents, 'Resources', 'sailboat-darwin-$arch'].join('/');
  }

  /// The environment's PATH variable as it is spelled (Windows: "Path").
  static String get _pathKey => Platform.environment.keys.where((k) => k.toUpperCase() == 'PATH').firstOrNull ?? 'PATH';

  static Map<String, String> get _env {
    final String path;
    if (_win) {
      // Where Claude Code's installer, npm and winget put claude, git, gh.
      final appData = Platform.environment['APPDATA'] ?? '';
      final local = Platform.environment['LOCALAPPDATA'] ?? '';
      path = [
        [_home, '.local', 'bin'].join(_sep),
        if (appData.isNotEmpty) [appData, 'npm'].join(_sep),
        if (local.isNotEmpty) [local, 'Microsoft', 'WinGet', 'Links'].join(_sep),
        Platform.environment[_pathKey] ?? '',
      ].join(';');
    } else {
      // An app opened from Finder gets a bare PATH; claude, git and gh
      // usually live in one of these.
      path = [
        [_home, '.local', 'bin'].join('/'),
        [_home, '.claude', 'local'].join('/'),
        '/opt/homebrew/bin',
        '/usr/local/bin',
        Platform.environment['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin',
      ].join(':');
    }
    return {
      'RCLD_CONFIG_DIR': [_root, 'config'].join(_sep),
      'RCLD_DATA_DIR': [_root, 'data'].join(_sep),
      _pathKey: path,
    };
  }

  static Future<ProcessResult> _sailboat(List<String> args) =>
      Process.run(binary, args, environment: _env).timeout(const Duration(seconds: 15));

  static Future<bool> running() async {
    try {
      return (await _sailboat(['status'])).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<void>? _starting;
  static bool _switchingShare = false;

  /// Starts sailboat unless it is already up. It keeps running after the app
  /// quits, so sessions survive; on a Mac it ends at logout and starts again
  /// at the next login ([LocalAgent]).
  static Future<void> ensureRunning() => _starting ??= _ensureRunning().whenComplete(() => _starting = null);

  static Future<void> _ensureRunning() async {
    if (!supported) return;
    if (!File(binary).existsSync()) throw const LocalServerException('이 빌드에는 Sailboat가 들어 있지 않습니다.');
    final was = await _listenAddr();
    final fixed = await _writeConfig();
    if (await running()) {
      if (_switchingShare) {
        await _reloadShare();
        return;
      }
      // A server from before the app was updated keeps running (it outlives
      // the app): one of another version is started again from this one.
      final stale = await _staleVersion();
      if (!fixed && !stale) return;
      // It runs with the old settings, or is an older sailboat: start it again.
      if (was != null) await _stop(was);
    }
    final log = [_root, 'rcld.log'].join(_sep);
    if (_win) {
      // Detached: no console window, and it outlives the app; it writes
      // its log to the file it is given.
      await Directory(_root).create(recursive: true);
      await Process.start(
        binary,
        ['serve'],
        environment: {..._env, 'RCLD_LOG_FILE': log},
        mode: ProcessStartMode.detached,
      );
    } else if (!await _listening()) {
      await Directory(_root).create(recursive: true);
      // A login shell picks up the PATH from the user's profile as well.
      final shell = Platform.environment['SHELL'] ?? '/bin/zsh';
      final args = ['-lc', r'exec "$0" serve >>"$1" 2>&1', binary, log];
      // launchd gives a job less than the app has.
      final lang = Platform.environment['LANG'];
      final env = {..._env, 'LANG': ?lang};
      if (!await LocalAgent.start([shell, ...args], env)) {
        await Process.start(shell, args, environment: env, mode: ProcessStartMode.detached);
      }
    }
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (await running()) return;
    }
    throw LocalServerException('Sailboat가 시작되지 않았습니다. $log를 확인하세요.');
  }

  /// Whether the sailboat running is not the one in this app: `sailboat status`
  /// names the running server's version, `sailboat version` this binary's.
  static Future<bool> _staleVersion() async {
    try {
      String version(Object out) => RegExp(r'(?:sailboat|rcld) (\S+?)[,\s]').firstMatch('$out\n')?.group(1) ?? '';
      final running = version((await _sailboat(['status'])).stdout);
      final mine = version((await _sailboat(['version'])).stdout);
      return running.isNotEmpty && mine.isNotEmpty && running != mine;
    } catch (_) {
      return false;
    }
  }

  static Timer? _watch;

  /// Keeps sailboat up while the app is open: if it stops (it crashed, or was
  /// killed), it is started again within a few seconds.
  static void watch() {
    if (!supported || _watch != null) return;
    _watch = Timer.periodic(const Duration(seconds: 5), (_) => _check());
    unawaited(ensureRunning().catchError((Object e) => debugPrint('local sailboat: $e')));
  }

  static void unwatch() {
    _watch?.cancel();
    _watch = null;
  }

  static Future<void> _check() async {
    if (_switchingShare || _starting != null) return;
    if (await _listening() || _switchingShare) return;
    try {
      await ensureRunning();
    } catch (e) {
      debugPrint('local sailboat: $e');
    }
  }

  /// Whether something accepts connections on sailboat's port; cheaper than
  /// running `sailboat status` every few seconds.
  static Future<bool> _listening([String? at]) async {
    try {
      final addr = _dialable(at ?? (await _listenAddr())!);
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

  /// Where the local sailboat listens, from its config file. The app dials this
  /// rather than the address saved when it paired, which can be stale.
  static Future<String?> url() async {
    if (!supported) return null;
    final addr = await _listenAddr();
    return addr == null ? null : 'http://${_dialable(addr)}';
  }

  /// sailboat listening on every interface is reached on loopback from here.
  static String _dialable(String addr) => addr.startsWith('0.0.0.0:') ? '127.0.0.1:${addr.substring(8)}' : addr;

  static File get _config => File([_root, 'config', 'config.json'].join(_sep));

  /// How other devices reach the local sailboat, from its config: not at all
  /// (loopback, no tunnel), on this network (direct, on every interface),
  /// over the internet (a cloudflared quick tunnel), or at the user's own
  /// domain (a cloudflared named tunnel).
  static Future<LocalShare> share() async {
    final mode = (await _readConfig())['tunnel'];
    return switch (mode is Map ? mode['mode'] : null) {
      'direct' => LocalShare.network,
      'quick' => LocalShare.internet,
      'named' => LocalShare.domain,
      _ => LocalShare.off,
    };
  }

  /// Whether the config also lets devices on this network connect directly,
  /// beside the internet or own-domain tunnel (tunnel.lan).
  static Future<bool> lan() async {
    final t = (await _readConfig())['tunnel'];
    return t is Map && t['lan'] == true && (t['mode'] == 'quick' || t['mode'] == 'named');
  }

  /// The address a router's port forward gives this server (tunnel.external),
  /// or "".
  static Future<String> external() async {
    final t = (await _readConfig())['tunnel'];
    return t is Map ? '${t['external'] ?? ''}' : '';
  }

  /// [s] as "host:port" in the way sailboat reads it (a host name or an IP
  /// address and a port, no scheme; an IPv6 address in brackets), or null.
  static String? parseExternal(String s) {
    s = s.trim();
    final m = RegExp(r'^(\[[0-9a-fA-F:.]+\]|[^\s:/@?#\[\]]+):(\d{1,5})$').firstMatch(s);
    if (m == null) return null;
    final port = int.parse(m[2]!);
    if (port < 1 || port > 65535 || m[2]!.length > 1 && m[2]!.startsWith('0')) return null;
    var host = m[1]!.toLowerCase();
    if (host.startsWith('[')) {
      final inner = host.substring(1, host.length - 1);
      return inner == '::1' || inner == '::' || !inner.contains(':') ? null : '$host:$port';
    }
    if (host.endsWith('.')) host = host.substring(0, host.length - 1);
    final ip = RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(host);
    if (ip) {
      final o = host.split('.').map(int.parse).toList();
      if (o.any((x) => x > 255) || o[0] == 0 || o[0] == 127 || o[0] >= 224) return null;
      return '$host:$port';
    }
    final label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
    if (host.length > 253 || !host.split('.').every(label.hasMatch)) return null;
    return '$host:$port';
  }

  /// The own-domain tunnel in the config, to fill in the form with: its
  /// hostname, and whether a token is saved.
  static Future<({String hostname, bool hasToken})> domain() async {
    final t = (await _readConfig())['tunnel'];
    final tunnel = t is Map ? t : const {};
    final host = tunnel['mode'] == 'direct' ? '' : '${tunnel['hostname'] ?? ''}';
    return (hostname: host, hasToken: '${tunnel['token'] ?? ''}'.isNotEmpty);
  }

  /// The token in what the Cloudflare dashboard shows: the token alone, or a
  /// command that ends in it ("cloudflared service install eyJ..."); null if
  /// there is none.
  static String? parseToken(String s) {
    var tok = '';
    for (final f in s.trim().split(RegExp(r'\s+'))) {
      if (f.startsWith('eyJ') && f.length > tok.length) tok = f;
    }
    if (tok.isEmpty) return null;
    try {
      final m = jsonDecode(utf8.decode(base64.decode(base64.normalize(tok))));
      if (m is Map && m['a'] is String && m['t'] is String && m['s'] is String) return tok;
    } catch (_) {}
    return null;
  }

  /// The hostname in what was typed ("https://rcl.example.com/"); null if it
  /// is not one.
  static String? parseHostname(String s) {
    var h = s.trim();
    final i = h.indexOf('://');
    if (i >= 0) h = h.substring(i + 3);
    h = h.replaceAll(RegExp(r'/+$'), '').toLowerCase();
    if (h.isEmpty || !h.contains('.') || RegExp(r'[/:@\s]').hasMatch(h)) return null;
    return h;
  }

  /// Why [url] does not reach the sailboat with [serverId] (any sailboat, if
  /// empty), or null once it does. A new tunnel takes some seconds to come
  /// up, so this keeps trying for [patience].
  static Future<String?> probe(String url, String serverId, {Duration patience = const Duration(seconds: 30)}) async {
    final deadline = DateTime.now().add(patience);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      while (true) {
        String? why;
        try {
          final req = await client.getUrl(Uri.parse('${url.replaceAll(RegExp(r'/+$'), '')}/healthz'));
          final res = await req.close().timeout(const Duration(seconds: 8));
          final body = await res.transform(utf8.decoder).join();
          if (res.statusCode != 200) {
            why = 'HTTP ${res.statusCode}';
          } else {
            final m = jsonDecode(body);
            final id = m is Map ? '${m['serverId'] ?? ''}' : '';
            if (id.isEmpty) {
              why = 'Sailboat가 아닌 것이 응답합니다';
            } else if (serverId.isNotEmpty && id != serverId) {
              why = '다른 Sailboat가 응답합니다';
            }
          }
        } catch (e) {
          why = e is SocketException || e is HandshakeException ? '접속할 수 없음' : '$e';
        }
        if (why == null || DateTime.now().isAfter(deadline)) return why;
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    } finally {
      client.close(force: true);
    }
  }

  /// Changes how devices reach sailboat while leaving the running process up.
  /// A tunnel uses [rendezvous] if one has not been configured yet; the own
  /// domain uses [hostname] and [token], or those saved before.
  /// With [lan] (for the internet and the own domain; null keeps what the
  /// config has) devices on this network also connect directly. [external]
  /// is the address a router forwards to this server ("" for none, null
  /// keeps what the config has).
  static Future<void> setShare(
    LocalShare mode, {
    String? rendezvous,
    String? hostname,
    String? token,
    bool? lan,
    String? external,
  }) async {
    if (_switchingShare) throw const LocalServerException('공유 방식 변경이 진행 중입니다.');
    if ((mode == LocalShare.internet || mode == LocalShare.domain) && cloudflared() == null) {
      throw LocalServerException(
        _win
            ? 'cloudflared가 필요합니다. PowerShell에서 winget install Cloudflare.cloudflared로 설치하세요.'
            : 'cloudflared가 필요합니다. 터미널에서 brew install cloudflared로 설치하세요.',
      );
    }
    _switchingShare = true;
    try {
      await _starting;
      final previous = await _config.exists() ? await _config.readAsString() : null;
      if (!await _writeConfig(mode: mode, rendezvous: rendezvous, hostname: hostname, token: token, lan: lan, external: external)) return;
      final changed = await _config.readAsString();
      try {
        if (await running() || await _listening()) {
          await _reloadShare();
        } else {
          await ensureRunning();
        }
      } catch (_) {
        // Leave a concurrent config edit alone.
        if (await _config.exists() && await _config.readAsString() == changed) {
          if (previous == null) {
            await _config.delete();
          } else {
            await _saveConfig(previous);
          }
        }
        rethrow;
      }
    } finally {
      _switchingShare = false;
    }
  }

  static Future<void> _reloadShare() async {
    final result = await _sailboat(['reload']);
    if (result.exitCode == 0) return;
    final detail = '${result.stderr}'.trim();
    throw LocalServerException(detail.isEmpty ? '공유 방식을 적용하지 못했습니다.' : detail);
  }

  /// cloudflared in one of the places sailboat looks (its PATH, below).
  static String? cloudflared() {
    for (final dir in _env[_pathKey]!.split(_win ? ';' : ':')) {
      final f = File([dir, _win ? 'cloudflared.exe' : 'cloudflared'].join(_sep));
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
  /// in), on a port picked once and kept: loopback for off and the tunnels,
  /// every interface plus this Mac's current address for the network.
  /// A config sailboat wrote with its own defaults (a quick tunnel, before the
  /// app wrote one) is set to off. Returns whether the file changed.
  static Future<bool> _writeConfig({
    LocalShare? mode,
    String? rendezvous,
    String? hostname,
    String? token,
    bool? lan,
    String? external,
  }) async {
    final cfg = await _readConfig();
    final before = jsonEncode(cfg);
    final tunnel = cfg['tunnel'] is Map ? Map<String, dynamic>.from(cfg['tunnel'] as Map) : <String, dynamic>{};
    final wasDirect = tunnel['mode'] == 'direct';
    final addr = cfg['listenAddr'] as String? ?? '';
    // sailboat's own default config has a quick tunnel on 127.0.0.1:7878; the
    // app always picks its own port, so that one is not a choice.
    final ours = RegExp(r'^(127\.0\.0\.1|0\.0\.0\.0):\d+$').hasMatch(addr) && addr != '127.0.0.1:7878';
    final asked = mode != null;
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
        if (ip == null) throw LocalServerException('$thisComputer${_win ? '가' : '이'} 네트워크에 연결되어 있지 않습니다.');
        cfg['listenAddr'] = '0.0.0.0:$port';
        tunnel['mode'] = 'direct';
        tunnel['hostname'] = '$ip:$port';
      case LocalShare.internet:
        cfg['listenAddr'] = '127.0.0.1:$port';
        tunnel['mode'] = 'quick';
      case LocalShare.domain:
        cfg['listenAddr'] = '127.0.0.1:$port';
        if (hostname != null) tunnel['hostname'] = hostname;
        if (token != null) tunnel['token'] = token;
        if (wasDirect && hostname == null) tunnel.remove('hostname');
        if (asked && ('${tunnel['hostname'] ?? ''}'.isEmpty || '${tunnel['token'] ?? ''}'.isEmpty)) {
          throw const LocalServerException('도메인과 터널 토큰을 입력하세요.');
        }
        tunnel['mode'] = 'named';
    }
    if (mode == LocalShare.internet || mode == LocalShare.domain) {
      // Devices paired at an earlier address find the new one through it.
      final r = cfg['rendezvous'] is Map ? Map<String, dynamic>.from(cfg['rendezvous'] as Map) : <String, dynamic>{};
      if ((r['url'] as String? ?? '').isEmpty && rendezvous != null && rendezvous.isNotEmpty) {
        cfg['rendezvous'] = {...r, 'url': rendezvous};
      }
    }
    // A direct address means nothing to a tunnel; the own domain's hostname
    // is kept so that it is filled in next time.
    if (wasDirect && mode != LocalShare.network && mode != LocalShare.domain) tunnel.remove('hostname');
    // Beside a tunnel only: the other choices either are the direct address
    // or have none. The listen address stays on loopback, which is where the
    // tunnel reaches sailboat; sailboat listens on the network by itself.
    if ((mode == LocalShare.internet || mode == LocalShare.domain) && (lan ?? tunnel['lan'] == true)) {
      tunnel['lan'] = true;
    } else {
      tunnel.remove('lan');
    }
    // The external address is kept through every change of mode (sailboat
    // ignores it where it means nothing), so that coming back finds it.
    if (external != null) {
      if (external.isEmpty) {
        tunnel.remove('external');
      } else {
        tunnel['external'] = external;
      }
    }
    cfg['tunnel'] = tunnel;
    if (jsonEncode(cfg) == before) return false;
    await _saveConfig('${const JsonEncoder.withIndent('  ').convert(cfg)}\n');
    return true;
  }

  /// [_writeConfig], for tests.
  @visibleForTesting
  static Future<bool> writeConfigForTesting({LocalShare? mode, bool? lan, String? external}) =>
      _writeConfig(mode: mode, lan: lan, external: external);

  static Future<void> _saveConfig(String text) async {
    final file = _config;
    await file.parent.create(recursive: true);
    final pending = File('${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await pending.create(exclusive: true);
    try {
      if (!_win) {
        final result = await Process.run('/bin/chmod', ['600', pending.path]);
        if (result.exitCode != 0) throw LocalServerException('${result.stderr}'.trim());
      }
      await pending.writeAsString(text, flush: true);
      await pending.rename(file.path);
    } finally {
      if (await pending.exists()) await pending.delete();
    }
  }

  /// Stops the running sailboat: the process listening on addr, if that is
  /// sailboat (lsof shows the bundled binary as `sailboat-darwin-<arch>`).
  static Future<void> _stop(String addr) async {
    final port = addr.substring(addr.lastIndexOf(':') + 1);
    if (_win) {
      await _stopWindows(port);
    } else {
      await _stopMac(port);
    }
    // Its control socket closes before its port does: the next sailboat
    // would find the port taken and quit.
    for (var i = 0; i < 40 && (await running() || await _listening(addr)); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Windows: the process netstat shows listening on [port], if tasklist
  /// names it sailboat.exe.
  static Future<void> _stopWindows(String port) async {
    final r = await Process.run('netstat', ['-ano', '-p', 'TCP']);
    for (final line in '${r.stdout}'.split('\n')) {
      final f = line.trim().split(RegExp(r'\s+'));
      // TCP  127.0.0.1:53211  0.0.0.0:0  LISTENING  1234
      if (f.length < 5 || f[3] != 'LISTENING' || !f[1].endsWith(':$port')) continue;
      final pid = int.tryParse(f[4]);
      if (pid == null) continue;
      final t = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH']);
      final processes = '${t.stdout}'.toLowerCase().split('\n');
      if (processes.any((line) => line.startsWith('"sailboat.exe",') || line.startsWith('"rcld.exe",'))) {
        Process.killPid(pid);
      }
    }
  }

  static Future<void> _stopMac(String port) async {
    final r = await Process.run('/usr/sbin/lsof', ['-nP', '-iTCP:$port', '-sTCP:LISTEN', '-Fpc']);
    // Fields come one per line: p<pid>, then c<command>.
    String? pid;
    for (final line in '${r.stdout}'.split('\n')) {
      if (line.startsWith('p')) pid = line.substring(1);
      if (!line.startsWith('c') || pid == null) continue;
      final name = line.substring(1);
      if (name == 'sailboat' ||
          name == 'rcld' ||
          name.startsWith('sailboat-darwin') ||
          name.startsWith('rcld-darwin-')) {
        final process = int.tryParse(pid);
        if (process != null) Process.killPid(process);
      }
    }
  }

  /// This computer's sailboat is no longer used: it is not to start by itself.
  static Future<void> forget() async {
    if (supported && !_win) await LocalAgent.remove();
  }

  /// Starts sailboat and returns a fresh pairing link for it.
  static Future<PairLink> start() async {
    await ensureRunning();
    final r = await _sailboat(['pair', '-link']);
    if (r.exitCode != 0) throw LocalServerException('${r.stderr}'.trim());
    return PairLink.parse('${r.stdout}'.trim());
  }
}

enum LocalShare { off, network, internet, domain }

class LocalServerException implements Exception {
  const LocalServerException(this.message);
  final String message;
  @override
  String toString() => message;
}

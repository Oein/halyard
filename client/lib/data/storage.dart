// Persistent app data: the device's key and the paired servers.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/noise.dart';
import '../platform/os.dart';

class ServerProfile {
  ServerProfile({
    required this.serverId,
    required this.name,
    required this.url,
    required this.serverKey,
    this.rendezvous,
    List<String>? direct,
    this.paired = false,
    this.local = false,
    this.lastSession,
    this.alias,
    Set<String>? hiddenUsage,
    List<String>? agentOrder,
    Set<String>? hiddenAgents,
    Map<String, String>? pluginDigests,
    Set<String>? folderBookmarks,
    List<String>? accountOrder,
  }) : hiddenUsage = hiddenUsage ?? {},
       agentOrder = agentOrder ?? [],
       hiddenAgents = hiddenAgents ?? {},
       pluginDigests = pluginDigests ?? {},
       folderBookmarks = folderBookmarks ?? {},
       accountOrder = accountOrder ?? [],
       direct = direct ?? [];

  /// Stable id derived from the server key; also the rendezvous key.
  final String serverId;
  String name;
  String url;
  final Uint8List serverKey;
  String? rendezvous;

  /// The server's addresses on its own network ("host:port"), tried beside
  /// [url] when it has the LAN option on; empty otherwise. Only an owner's
  /// device is ever given them.
  List<String> direct;

  /// True once a handshake succeeded, so the pairing code is spent.
  bool paired;

  /// The sailboat the app runs on this computer (LocalServer).
  final bool local;

  /// The session last shown for this server, opened again when it is.
  String? lastSession;

  /// What this device calls the server, whatever the server calls itself.
  String? alias;

  /// Usage rows left out of the usage view on this device (see usageId).
  final Set<String> hiddenUsage;

  /// The order this device lists the agents and the Claude accounts in (ids);
  /// those not in it follow, as the server lists them.
  List<String> agentOrder, accountOrder;

  /// Agents this device does not offer for new sessions.
  final Set<String> hiddenAgents;

  /// Exact versions approved on this device for this server.
  final Map<String, String> pluginDigests;

  /// Server paths pinned in this device's folder picker.
  final Set<String> folderBookmarks;

  /// The name shown: the alias if there is one; the local server is
  /// "이 Mac" ("이 PC" on Windows) until its owner names it.
  String get label {
    if (alias?.trim().isNotEmpty ?? false) return alias!.trim();
    return local && (name.isEmpty || name == Platform.localHostname) ? (Os.isWindows ? '이 PC' : '이 Mac') : name;
  }

  /// The server's own name when an alias stands in for it.
  String? get aliased => (alias?.trim().isNotEmpty ?? false) && name.isNotEmpty && name != alias!.trim() ? name : null;

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'name': name,
    'url': url,
    'serverKey': base64Encode(serverKey),
    if (rendezvous != null) 'rendezvous': rendezvous,
    if (direct.isNotEmpty) 'direct': direct,
    'paired': paired,
    if (local) 'local': true,
    'lastSession': ?lastSession,
    if (alias?.trim().isNotEmpty ?? false) 'alias': alias!.trim(),
    if (hiddenUsage.isNotEmpty) 'hiddenUsage': hiddenUsage.toList()..sort(),
    if (agentOrder.isNotEmpty) 'agentOrder': agentOrder,
    if (pluginDigests.isNotEmpty) 'pluginDigests': pluginDigests,
    if (folderBookmarks.isNotEmpty) 'folderBookmarks': folderBookmarks.toList(),
    if (hiddenAgents.isNotEmpty) 'hiddenAgents': hiddenAgents.toList()..sort(),
    if (accountOrder.isNotEmpty) 'accountOrder': accountOrder,
  };

  factory ServerProfile.fromJson(Map<String, dynamic> j) => ServerProfile(
    serverId: j['serverId'] as String,
    name: j['name'] as String? ?? '',
    url: j['url'] as String,
    serverKey: base64Decode(j['serverKey'] as String),
    rendezvous: j['rendezvous'] as String?,
    direct: [for (final a in j['direct'] as List? ?? const []) a as String],
    paired: j['paired'] as bool? ?? false,
    local: j['local'] as bool? ?? false,
    lastSession: j['lastSession'] as String?,
    alias: j['alias'] as String?,
    hiddenUsage: {for (final id in j['hiddenUsage'] as List? ?? const []) id as String},
    agentOrder: [for (final id in j['agentOrder'] as List? ?? const []) id as String],
    pluginDigests: Map<String, String>.from(j['pluginDigests'] as Map? ?? const {}),
    folderBookmarks: (j['folderBookmarks'] as List? ?? const []).whereType<String>().toSet(),
    hiddenAgents: {for (final id in j['hiddenAgents'] as List? ?? const []) id as String},
    accountOrder: [for (final id in j['accountOrder'] as List? ?? const []) id as String],
  );
}

/// Key-value storage: the platform keychain where it works, a private file
/// otherwise (Linux development builds, unsigned macOS builds).
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);

  static Future<KeyValueStore> open() async {
    if (kIsWeb) return _BrowserStore(await SharedPreferences.getInstance());
    final file = await _FileStore.open();
    if (Os.isLinux) return file;
    return _SecureStore(file);
  }
}

/// The browser's storage for this site (localStorage).
class _BrowserStore implements KeyValueStore {
  _BrowserStore(this._prefs);
  final SharedPreferences _prefs;

  @override
  Future<String?> read(String key) async => _prefs.getString(key);
  @override
  Future<void> write(String key, String value) => _prefs.setString(key, value);
  @override
  Future<void> delete(String key) => _prefs.remove(key);
}

class _SecureStore implements KeyValueStore {
  _SecureStore(this._fallback);
  final _FileStore _fallback;
  final _s = const FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
    mOptions: MacOsOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );
  bool _broken = false;

  Future<T> _try<T>(Future<T> Function() secure, Future<T> Function() file) async {
    if (_broken) return file();
    try {
      return await secure();
    } catch (e) {
      debugPrint('keychain unavailable, using file storage: $e');
      _broken = true;
      return file();
    }
  }

  @override
  Future<String?> read(String key) => _try(() async {
    final v = await _s.read(key: key);
    // Data written while the keychain was unavailable.
    return v ?? await _fallback.read(key);
  }, () => _fallback.read(key));

  @override
  Future<void> write(String key, String value) =>
      _try(() => _s.write(key: key, value: value), () => _fallback.write(key, value));

  @override
  Future<void> delete(String key) async {
    await _try(() => _s.delete(key: key), () async {});
    await _fallback.delete(key);
  }
}

class _FileStore implements KeyValueStore {
  _FileStore(this._file, this._data);
  final File _file;
  final Map<String, String> _data;

  static Future<_FileStore> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final f = File('${dir.path}/remote-cl.json');
    if (Os.isMacOS && !await f.exists()) await _fromSandbox(dir, f);
    var data = <String, String>{};
    if (await f.exists()) {
      try {
        data = (jsonDecode(await f.readAsString()) as Map).cast<String, String>();
      } catch (_) {}
    }
    return _FileStore(f, data);
  }

  /// Earlier macOS builds were sandboxed and kept this file in the app's
  /// container; bring it over so paired servers survive the move.
  static Future<void> _fromSandbox(Directory dir, File f) async {
    final home = Os.environment['HOME'] ?? '';
    if (home.isEmpty || !dir.path.startsWith(home) || dir.path.contains('/Library/Containers/')) return;
    final bundle = dir.path.split('/').last;
    final old = File('$home/Library/Containers/$bundle/Data${dir.path.substring(home.length)}/remote-cl.json');
    try {
      if (await old.exists()) await old.copy(f.path);
    } catch (e) {
      debugPrint('could not copy sandboxed settings: $e');
    }
  }

  Future<void> _saving = Future.value();

  // Saves run one at a time: concurrent writers would share the temp file.
  Future<void> _save() {
    final next = _saving.then((_) async {
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(jsonEncode(_data), flush: true);
      if (!Os.isWindows) {
        await Process.run('chmod', ['600', tmp.path]);
      }
      await tmp.rename(_file.path);
    });
    _saving = next.catchError((_) {});
    return next;
  }

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
    await _save();
  }

  @override
  Future<void> delete(String key) async {
    if (_data.remove(key) != null) await _save();
  }
}

class AppStorage {
  AppStorage(this._kv);
  final KeyValueStore _kv;

  static Future<AppStorage> open() async => AppStorage(await KeyValueStore.open());

  /// The device's Noise static key, created on first launch. A [scope] keeps a separate key (the browser uses one
  /// per share link, so a link shows only what it shares).
  Future<DhKeyPair> identity({String? scope}) async {
    final key = scope == null ? 'identity' : 'identity:$scope';
    final s = await _kv.read(key);
    if (s != null) {
      return DhKeyPair.fromPrivate(base64Decode(s));
    }
    final kp = await DhKeyPair.generate();
    await _kv.write(key, base64Encode(kp.privateKey));
    return kp;
  }

  Future<List<ServerProfile>> servers() async {
    final s = await _kv.read('servers');
    if (s == null) return [];
    try {
      return [for (final j in jsonDecode(s) as List) ServerProfile.fromJson(j as Map<String, dynamic>)];
    } catch (_) {
      return [];
    }
  }

  Future<void> saveServers(List<ServerProfile> servers) =>
      _kv.write('servers', jsonEncode([for (final s in servers) s.toJson()]));

  Future<String?> get(String key) => _kv.read('pref:$key');
  Future<void> set(String key, String value) => _kv.write('pref:$key', value);
}

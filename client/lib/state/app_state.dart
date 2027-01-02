// Everything the app keeps across screens: this device's identity, the
// paired servers, and a live connection to each of them, one of which is
// shown.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/widgets.dart';

import '../core/models.dart';
import '../core/noise.dart';

import 'package:xterm/xterm.dart' show TerminalTheme;

import '../ui/themes.dart';
import '../data/storage.dart';
import '../platform/notifications.dart';
import 'alerts.dart';
import 'local_server.dart';
import 'notices.dart';
import '../platform/download_parts.dart';
import 'server_conn.dart';
import 'updater.dart';
import '../platform/os.dart';

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState._(this._storage, this.identity, this.servers, this.deviceName, this.themeMode);

  final AppStorage _storage;
  final DhKeyPair identity;
  final List<ServerProfile> servers;
  String deviceName;
  ThemeMode themeMode;
  final notices = NoticeStore();

  /// The app's own updates; started by main().
  final updater = Updater();

  /// The connection shown.
  ServerConn? conn;

  /// Every open connection by server id. They all stay up, so switching
  /// servers is instant instead of a fresh handshake and state load.
  final Map<String, ServerConn> _conns = {};

  /// [connect]: open the saved servers. A share page does not: its link's
  /// identity would reach them unpaired, which the server counts as a
  /// failed attempt, before [pair] joins with the link.
  static Future<AppState> load({String? identityScope, bool connect = true}) async {
    final storage = await AppStorage.open();
    final identity = await storage.identity(scope: identityScope);
    final (servers, name, last) = await (storage.servers(), storage.get('deviceName'), storage.get('lastServer')).wait;
    final s = AppState._(storage, identity, servers, name ?? _defaultDeviceName(), ThemeMode.dark);
    await s._loadPrefs();
    WidgetsBinding.instance.addObserver(s);
    final life = WidgetsBinding.instance.lifecycleState;
    s.foreground = life == null || life == AppLifecycleState.resumed;
    final pick = servers.where((x) => x.serverId == last).firstOrNull ?? servers.firstOrNull;
    if (connect) {
      if (pick != null) s._open(pick);
      for (final p in servers) {
        if (p.paired && p != pick) s._connect(p);
      }
    }
    s._watchLocal();
    unawaited(DownloadPart.sweep());
    return s;
  }

  /// An app state with no servers, for tests.
  @visibleForTesting
  static Future<AppState> forTest(AppStorage storage, DhKeyPair identity) async {
    final s = AppState._(storage, identity, [], 'test', ThemeMode.dark);
    await s._loadPrefs();
    return s;
  }

  /// This device's display preferences.
  Future<void> _loadPrefs() async {
    const optional = {'keybindings', 'sessionViews', 'themes', 'terminalPrefs'};
    final keys = [
      'theme',
      'zoom',
      'sidebarWidth',
      'inspectorWidth',
      'unfocusedDim',
      'terminalDefault',
      'bypassPermissionsByDefault',
      'muteUntil',
      'uploadImagesAsWebp',
      'fileEditor',
      'compactHeader',
      'swapAccountBadge',
      'nativeFullScreen',
      'keepInTray',
      'autoUpdate',
      'usageGraph',
      'lastAgent',
      'sidebarOpen',
      'inspectorOpen',
      'darkTheme',
      'lightTheme',
      'terminalTheme',
      ...optional,
      for (final kind in AlertKind.values) 'notify.${kind.name}',
    ];
    final values = await Future.wait(keys.map((key) async {
      try {
        return await _storage.get(key);
      } catch (_) {
        if (optional.contains(key)) return null;
        rethrow;
      }
    }));
    final prefs = Map.fromIterables(keys, values);
    themeMode = switch (prefs['theme']) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
    zoom = double.tryParse(prefs['zoom'] ?? '') ?? 1;
    sidebarWidth = double.tryParse(prefs['sidebarWidth'] ?? '') ?? defaultSidebarWidth;
    inspectorWidth = double.tryParse(prefs['inspectorWidth'] ?? '') ?? defaultInspectorWidth;
    unfocusedDim = (double.tryParse(prefs['unfocusedDim'] ?? '') ?? defaultUnfocusedDim).clamp(0, maxDim);
    terminalDefault = prefs['terminalDefault'] == 'true';
    bypassPermissionsByDefault = prefs['bypassPermissionsByDefault'] == 'true';
    muteUntil = int.tryParse(prefs['muteUntil'] ?? '') ?? 0;
    uploadImagesAsWebp = prefs['uploadImagesAsWebp'] == 'true';
    final editor = prefs['fileEditor'];
    fileEditor = FileEditor.values.where((value) => value.name == editor).firstOrNull ?? FileEditor.preview;
    for (final k in AlertKind.values) {
      if (prefs['notify.${k.name}'] == 'false') _notifyOff.add(k);
    }
    compactHeader = prefs['compactHeader'] == 'true';
    swapAccountBadge = prefs['swapAccountBadge'] == 'true';
    nativeFullScreen = prefs['nativeFullScreen'] != 'false';
    keepInTray = prefs['keepInTray'] != 'false';
    updater.auto = prefs['autoUpdate'] != 'false';
    usageGraph = prefs['usageGraph'] != 'false';
    unawaited(_tellNativeFullScreen());
    lastAgent = prefs['lastAgent'] ?? 'claude';
    try {
      final kb = prefs['keybindings'];
      if (kb != null) keybindings = Map<String, String>.from(jsonDecode(kb) as Map);
    } catch (_) {
      keybindings = {};
    }
    sidebarOpen = prefs['sidebarOpen'] != 'false';
    inspectorOpen = prefs['inspectorOpen'] != 'false';
    try {
      final v = jsonDecode(prefs['sessionViews'] ?? '{}') as Map<String, dynamic>;
      _views.addAll(v.map((k, v) => MapEntry(k, v == true)));
    } catch (_) {}
    try {
      for (final t in jsonDecode(prefs['themes'] ?? '[]') as List) {
        customThemes.add(AppTheme.fromJson(t as Map<String, dynamic>));
      }
    } catch (_) {}
    darkThemeId = prefs['darkTheme'] ?? darkThemeId;
    lightThemeId = prefs['lightTheme'] ?? lightThemeId;
    final term = prefs['terminalTheme'];
    terminalThemeId = term == null || term.isEmpty ? null : term;
    try {
      terminalPrefs = TerminalPrefs.fromJson(jsonDecode(prefs['terminalPrefs'] ?? '{}') as Map<String, dynamic>);
    } catch (_) {}
  }

  // Themes: one for dark mode and one for light, from the built-in ones
  // and those made in the editor.

  final List<AppTheme> customThemes = [];
  String darkThemeId = 'halyard-dark', lightThemeId = 'halyard-light';
  TerminalPrefs terminalPrefs = const TerminalPrefs();

  List<AppTheme> get themes => [...builtInThemes, ...customThemes];

  AppTheme? themeById(String id) => themes.where((t) => t.id == id).firstOrNull;

  /// The theme for [b], falling back to the built-in one if it is gone.
  AppTheme themeFor(Brightness b) {
    final dark = b == Brightness.dark;
    final t = themeById(dark ? darkThemeId : lightThemeId);
    return t != null && t.dark == dark ? t : builtInThemes[dark ? 0 : 1];
  }

  /// The theme whose terminal colors the terminal uses; null follows the
  /// app's theme.
  String? terminalThemeId;

  /// The terminal's colors under the app's [b] theme.
  TerminalTheme terminalFor(Brightness b) {
    final id = terminalThemeId;
    return (id == null ? null : themeById(id))?.terminal ?? themeFor(b).terminal;
  }

  Future<void> setTerminalTheme(String? id) async {
    terminalThemeId = id;
    notifyListeners();
    await _storage.set('terminalTheme', id ?? '');
  }

  AppTheme get darkTheme => themeFor(Brightness.dark);
  AppTheme get lightTheme => themeFor(Brightness.light);

  /// Shows [t]: it becomes the theme for its brightness, and unless the
  /// app follows the system, that brightness is shown.
  Future<void> useTheme(AppTheme t) async {
    if (t.dark) {
      darkThemeId = t.id;
    } else {
      lightThemeId = t.id;
    }
    if (themeMode != ThemeMode.system) themeMode = t.dark ? ThemeMode.dark : ThemeMode.light;
    notifyListeners();
    await _storage.set(t.dark ? 'darkTheme' : 'lightTheme', t.id);
    await _storage.set('theme', themeMode.name);
  }

  /// Adds or replaces a theme made in the editor.
  Future<void> saveTheme(AppTheme t) async {
    final i = customThemes.indexWhere((x) => x.id == t.id);
    if (i < 0) {
      customThemes.add(t);
    } else {
      customThemes[i] = t;
    }
    notifyListeners();
    await _saveThemes();
  }

  Future<void> deleteTheme(AppTheme t) async {
    customThemes.removeWhere((x) => x.id == t.id);
    notifyListeners();
    await _saveThemes();
  }

  Future<void> _saveThemes() => _storage.set('themes', jsonEncode([for (final t in customThemes) t.toJson()]));

  void setTerminalPrefs(TerminalPrefs p, {bool save = true}) {
    terminalPrefs = p;
    notifyListeners();
    if (save) unawaited(_storage.set('terminalPrefs', jsonEncode(p.toJson())));
  }

  static String _defaultDeviceName() {
    if (kIsWeb) return 'browser';
    final os = switch (Platform.operatingSystem) {
      'ios' => 'iPhone',
      'macos' => 'Mac',
      'windows' => 'Windows PC',
      final other => other,
    };
    final host = Platform.localHostname.split('.').first;
    return host.isEmpty || host == 'localhost' ? os : '$os ($host)';
  }

  void _open(ServerProfile p, {String? pairCode}) {
    conn = _connect(p, pairCode: pairCode);
    _storage.set('lastServer', p.serverId);
    notifyListeners();
  }

  /// The connection to [p], opened if there is none. A pairing code always
  /// starts a fresh one.
  ServerConn _connect(ServerProfile p, {String? pairCode}) {
    final have = _conns[p.serverId];
    if (have != null && pairCode == null) return have;
    have?.dispose();
    // After a reboot the local sailboat is gone; the connection keeps retrying
    // until it is back.
    if (p.local) unawaited(LocalServer.ensureRunning().catchError((Object e) => debugPrint('local sailboat: $e')));
    final c = _conns[p.serverId] = ServerConn(
      profile: p,
      identity: identity,
      deviceName: deviceName,
      pairCode: pairCode,
      onProfileChanged: _saveServers,
      deviceMuteUntil: () => muteUntil,
    )..start();
    // Ends with the connection: its stream closes when it is disposed.
    c.sessionAlerts.listen((a) => onSessionAlert(p.serverId, a));
    return c;
  }

  Iterable<ServerConn> get serverConnections => _conns.values;

  int muteUntil = 0;
  Future<void> _muteSave = Future.value();

  Future<void> setAppMute(int minutes) async {
    muteUntil = minutes <= 0 ? minutes : DateTime.now().add(Duration(minutes: minutes)).millisecondsSinceEpoch;
    notifyListeners();
    final until = muteUntil;
    final saved = _muteSave.catchError((Object _) {}).then((_) => _storage.set('muteUntil', '$until'));
    _muteSave = saved;
    await Future.wait([saved, ..._conns.values.map((c) => c.syncDeviceMute())]);
  }

  // Notifications: which kinds of alerts the user wants (all, unless
  // turned off in the settings).

  final Set<AlertKind> _notifyOff = {};

  bool notifyOn(AlertKind k) => !_notifyOff.contains(k);

  void setNotify(AlertKind k, bool on) {
    if (on) {
      _notifyOff.remove(k);
    } else {
      _notifyOff.add(k);
    }
    notifyListeners();
    unawaited(_storage.set('notify.${k.name}', '$on'));
  }

  /// Whether the app is in front: resumed, which on a desktop also means
  /// its window has the focus.
  bool foreground = true;

  /// Shows server [serverId]'s [a] as a notification unless the user would
  /// not want it, or is looking at the session already.
  @visibleForTesting
  void onSessionAlert(String serverId, SessionAlert a) {
    final key = VisibleSessions.key(serverId, a.sessionId);
    final conn = _conns[serverId];
    if (muteActive(muteUntil) || conn?.doNotDisturbForSession(a.sessionId) == true) return;
    final n = Notifications.instance;
    final show = shouldNotify(
      supported: n.supported,
      enabled: notifyOn(a.kind),
      foreground: foreground,
      visible: VisibleSessions.contains(key),
    );
    final s = conn?.sessions[a.sessionId];
    final title = a.title.isNotEmpty ? a.title : s?.title ?? '';
    final body = alertBody(a.kind, a.detail, agents: s?.runningAgents ?? 0, workflows: s?.runningWorkflows ?? 0);
    if (notifyOn(a.kind)) {
      final running = (agents: s?.runningAgents ?? 0, workflows: s?.runningWorkflows ?? 0);
      notices.add(
        AppNotice(
          '${alertTitle(title)}\n$body',
          title: alertTitle(title),
          status: alertBody(a.kind, '', agents: running.agents, workflows: running.workflows),
          body: a.detail.trim().isEmpty ? null : a.detail.trim(),
          kind: noticeKind(a.kind),
          group: key,
          actionLabel: '세션 열기',
          onAction: () => openFromNotification(key),
        ),
      );
    }
    if (show) unawaited(n.show(id: alertId(key), title: alertTitle(title), body: body, payload: key));
  }

  /// A session to open, as (server id, session id), from a notification
  /// the user clicked; the home screen for that server takes it.
  final openRequest = ValueNotifier<(String, String)?>(null);

  /// Opens the session a notification's [payload] ("serverId|sessionId")
  /// is about, switching to its server.
  void openFromNotification(String payload) {
    final i = payload.lastIndexOf('|');
    if (i < 0) return;
    final serverId = payload.substring(0, i), sessionId = payload.substring(i + 1);
    final p = servers.where((s) => s.serverId == serverId).firstOrNull;
    if (p == null || sessionId.isEmpty) return;
    select(p);
    openRequest.value = (serverId, sessionId);
  }

  /// Names [p] on this device only; empty takes the alias away.
  Future<void> setAlias(ServerProfile p, String alias) async {
    p.alias = alias.trim().isEmpty ? null : alias.trim();
    await _saveServers();
  }

  Future<void> _saveServers() async {
    await _storage.saveServers(servers);
    _watchLocal();
    notifyListeners();
  }

  /// Once this computer's sailboat is in use, it stays up while the app is
  /// open, whichever server is shown.
  void _watchLocal() => localServer != null ? LocalServer.watch() : LocalServer.unwatch();

  /// The paired sailboat on this computer, if the user has used it.
  ServerProfile? get localServer => servers.where((s) => s.local && s.paired).firstOrNull;

  /// Other servers, without the local one (menus list that one first).
  List<ServerProfile> get remoteServers => [
    for (final s in servers)
      if (!s.local) s,
  ];

  void select(ServerProfile p) {
    if (conn?.profile.serverId == p.serverId) return;
    _open(p);
  }

  /// Adds the server from a pairing link and connects to it. The pairing
  /// code is spent by the first successful handshake.
  /// Starts the sailboat bundled with the app and connects to it, pairing on
  /// first use.
  Future<void> useLocal() async {
    final known = localServer;
    if (known != null) return select(known);
    final link = await LocalServer.start();
    final existing = servers.where((s) => s.serverId == link.serverId).firstOrNull;
    if (existing != null && existing.paired && existing.local) {
      _open(existing);
      await _storage.set('lastServer', existing.serverId);
      return;
    }
    await pair(link, local: true);
  }

  Future<void> pair(PairLink link, {bool local = false}) async {
    final existing = servers.where((s) => s.serverId == link.serverId && link.serverId.isNotEmpty).firstOrNull;
    final ServerProfile p;
    if (existing != null && existing.local == local && listEquals(existing.serverKey, link.serverKey)) {
      existing
        ..url = link.url
        ..rendezvous = link.rendezvous ?? existing.rendezvous
        ..direct = link.direct
        ..paired = false;
      p = existing;
    } else {
      p = ServerProfile(
        serverId: link.serverId,
        name: link.name ?? Uri.tryParse(link.url)?.host ?? 'server',
        url: link.url,
        serverKey: link.serverKey,
        rendezvous: link.rendezvous,
        direct: link.direct,
        local: local,
      );
      servers.removeWhere((s) => s.serverId == p.serverId && p.serverId.isNotEmpty);
      servers.add(p);
    }
    await _saveServers();
    _open(p, pairCode: link.code);
  }

  Future<void> forget(ServerProfile p) async {
    servers.removeWhere((s) => s.serverId == p.serverId);
    final gone = _conns.remove(p.serverId);
    if (conn == gone) {
      conn = null;
      final next = servers.firstOrNull;
      if (next != null) _open(next);
    }
    // After the switch, so nothing shows a closed connection meanwhile.
    gone?.dispose();
    notifyListeners();
    await _saveServers();
    if (p.local) await LocalServer.forget();
  }

  /// How much larger than normal the whole UI is drawn (⌘+ / ⌘-).
  double zoom = 1;
  static const _zooms = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0];

  /// One step larger (+1) or smaller (-1), as browsers step; 0 resets.
  Future<void> stepZoom(int dir) {
    final i = _zooms.indexWhere((z) => z >= zoom - 0.001);
    final at = i < 0 ? _zooms.length - 1 : i;
    return setZoom(dir == 0 ? 1 : _zooms[(at + dir).clamp(0, _zooms.length - 1)]);
  }

  Future<void> setZoom(double scale) async {
    if (zoom == scale) return;
    zoom = scale;
    notifyListeners();
    await _storage.set('zoom', '$zoom');
  }

  /// Desktop pane widths, dragged by their edges.
  static const defaultSidebarWidth = 264.0, defaultInspectorWidth = 288.0;

  /// The sidebar and the inspector, shown or not: the window's, whichever
  /// server it shows.
  bool sidebarOpen = true, inspectorOpen = true;

  void setPanels({bool? sidebar, bool? inspector}) {
    sidebarOpen = sidebar ?? sidebarOpen;
    inspectorOpen = inspector ?? inspectorOpen;
    notifyListeners();
    unawaited(_storage.set('sidebarOpen', '$sidebarOpen'));
    unawaited(_storage.set('inspectorOpen', '$inspectorOpen'));
  }

  /// Shortcuts the user set, by command id (encodeShortcut; "" for none),
  /// in place of the commands' own.
  Map<String, String> keybindings = {};

  /// Sets command [id]'s shortcut to [encoded] ("" for none), or back to
  /// its own with null.
  void setKeybinding(String id, String? encoded) {
    if (encoded == null) {
      keybindings.remove(id);
    } else {
      keybindings[id] = encoded;
    }
    keybindings = Map.of(keybindings);
    notifyListeners();
    unawaited(_storage.set('keybindings', jsonEncode(keybindings)));
  }

  /// The agent new sessions start with (a [CodingAgent] id): the one
  /// picked last.
  String lastAgent = 'claude';

  void setLastAgent(String id) {
    if (id == lastAgent) return;
    lastAgent = id;
    notifyListeners();
    unawaited(_storage.set('lastAgent', id));
  }

  /// Desktop: closing the window leaves the app in the menu bar (the
  /// notification area on Windows), running, rather than quitting it.
  bool keepInTray = true;

  void setKeepInTray(bool on) {
    keepInTray = on;
    notifyListeners();
    unawaited(_storage.set('keepInTray', '$on'));
  }

  /// Whether new versions are looked for (and on a desktop downloaded)
  /// without being asked.
  void setAutoUpdate(bool on) {
    updater.setAuto(on);
    unawaited(_storage.set('autoUpdate', '$on'));
  }

  /// macOS: its own full screen (a Space of its own), the default; off,
  /// the window fills the screen in its Space instead, which keeps the
  /// frame rate on a ProMotion display (macOS gives an app in its own full
  /// screen far fewer frames there).
  bool nativeFullScreen = true;

  void setNativeFullScreen(bool on) {
    nativeFullScreen = on;
    notifyListeners();
    unawaited(_storage.set('nativeFullScreen', '$on'));
    unawaited(_tellNativeFullScreen());
  }

  Future<void> _tellNativeFullScreen() async {
    if (kIsWeb || !Os.isMacOS) return;
    try {
      await const MethodChannel('remote_cl/window').invokeMethod('setNativeFullScreen', nativeFullScreen);
    } catch (_) {
      // a build without it
    }
  }

  FileEditor fileEditor = FileEditor.preview;

  void setFileEditor(FileEditor editor) {
    fileEditor = editor;
    notifyListeners();
    unawaited(_storage.set('fileEditor', editor.name));
  }

  bool uploadImagesAsWebp = false;

  void setUploadImagesAsWebp(bool on) {
    uploadImagesAsWebp = on;
    notifyListeners();
    unawaited(_storage.set('uploadImagesAsWebp', '$on'));
  }

  /// The usage graph under an agent's limits.
  bool usageGraph = true;

  void setUsageGraph(bool on) {
    usageGraph = on;
    notifyListeners();
    unawaited(_storage.set('usageGraph', '$on'));
  }

  /// Session headers in one line (title only) rather than two.
  bool compactHeader = false;

  void setCompactHeader(bool on) {
    compactHeader = on;
    notifyListeners();
    unawaited(_storage.set('compactHeader', '$on'));
  }

  /// The account's badge in the agent icon's place, the agent small at its
  /// top right (see AgentIcon), rather than the other way round.
  bool swapAccountBadge = false;

  void setSwapAccountBadge(bool on) {
    swapAccountBadge = on;
    notifyListeners();
    unawaited(_storage.set('swapAccountBadge', '$on'));
  }

  /// Flutter's frame timing graphs over the app, for finding out why it
  /// stutters or flickers. Not kept across launches.
  bool performanceOverlay = false;

  void setPerformanceOverlay(bool on) {
    performanceOverlay = on;
    notifyListeners();
  }

  /// How much a split pane without the focus darkens: 0 not at all.
  static const defaultUnfocusedDim = 0.35, maxDim = 0.8;
  double unfocusedDim = defaultUnfocusedDim;

  void setUnfocusedDim(double v, {bool save = false}) {
    unfocusedDim = v.clamp(0, maxDim);
    notifyListeners();
    if (save) unawaited(_storage.set('unfocusedDim', '$unfocusedDim'));
  }

  double sidebarWidth = defaultSidebarWidth;
  double inspectorWidth = defaultInspectorWidth;

  /// Sets the widths while dragging; [save] once the drag ends.
  void setPaneWidths({double? sidebar, double? inspector, bool save = false}) {
    sidebarWidth = (sidebar ?? sidebarWidth).clamp(200, 520);
    inspectorWidth = (inspector ?? inspectorWidth).clamp(220, 640);
    notifyListeners();
    if (save) {
      unawaited(_storage.set('sidebarWidth', '$sidebarWidth'));
      unawaited(_storage.set('inspectorWidth', '$inspectorWidth'));
    }
  }

  /// Sessions shown as the bare Claude Code terminal (true) or as the
  /// chat (false). Sessions nobody chose for follow [terminalDefault].
  final Map<String, bool> _views = {};
  bool terminalDefault = false;

  bool bypassPermissionsByDefault = false;

  Future<void> setBypassPermissionsByDefault(bool on) async {
    bypassPermissionsByDefault = on;
    notifyListeners();
    await _storage.set('bypassPermissionsByDefault', '$on');
  }

  bool terminalView(String sessionId) => _views[sessionId] ?? terminalDefault;

  void setTerminalView(String sessionId, bool on) {
    _views.remove(sessionId);
    if (on != terminalDefault) _views[sessionId] = on;
    // Oldest choices go first; the map keeps insertion order.
    while (_views.length > 500) {
      _views.remove(_views.keys.first);
    }
    notifyListeners();
    unawaited(_storage.set('sessionViews', jsonEncode(_views)));
  }

  Future<void> setTerminalDefault(bool on) async {
    terminalDefault = on;
    _views.removeWhere((_, v) => v == on);
    notifyListeners();
    await _storage.set('terminalDefault', '$on');
    await _storage.set('sessionViews', jsonEncode(_views));
  }

  Future<void> setThemeMode(ThemeMode m) async {
    themeMode = m;
    await _storage.set('theme', m.name);
    notifyListeners();
  }

  Future<void> setDeviceName(String name) async {
    deviceName = name;
    await _storage.set('deviceName', name);
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    for (final c in _conns.values) {
      c.focused = state == AppLifecycleState.resumed;
    }
    if (state == AppLifecycleState.resumed) {
      updater.checkIfDue();
      if (_conns.values.any((c) => c.profile.local)) {
        unawaited(LocalServer.ensureRunning().catchError((Object e) => debugPrint('local sailboat: $e')));
      }
      for (final c in _conns.values) {
        c.wake();
      }
    }
  }
}

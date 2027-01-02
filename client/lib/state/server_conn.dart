// A live link to one server: keeps reconnecting, mirrors its projects and
// sessions, and routes pushes to open sessions.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../core/connection.dart';
import '../core/dial.dart';
import '../core/models.dart';
import '../core/order.dart';
import '../core/noise.dart';
import '../core/transfer.dart';
import '../data/storage.dart';
import '../platform/download_parts.dart';
import '../platform/push.dart';
import 'accounts.dart';
import 'local_server.dart';
import 'port_forward.dart';
import 'session_controller.dart';

bool _sameJson(Object? old, Object? current) {
  if (old == current) return true;
  if (old is List && current is List) {
    if (old.length != current.length) return false;
    for (var i = 0; i < old.length; i++) {
      if (!_sameJson(old[i], current[i])) return false;
    }
    return true;
  }
  if (old is Map && current is Map) {
    if (old.length != current.length) return false;
    return old.entries.every((entry) => current.containsKey(entry.key) && _sameJson(entry.value, current[entry.key]));
  }
  return false;
}

@visibleForTesting
bool sameSessionMetadata(Map<String, dynamic> old, Map<String, dynamic> current) {
  const replyFields = {'streaming', 'streamingCut'};
  for (final key in current.keys) {
    if (!replyFields.contains(key) && (!old.containsKey(key) || !_sameJson(old[key], current[key]))) return false;
  }
  return old.keys.every((key) => replyFields.contains(key) || current.containsKey(key));
}

enum LinkStatus { connecting, connected, offline, rejected }

class ServerConn extends ChangeNotifier {
  ServerConn({
    required this.profile,
    required this.identity,
    required this.deviceName,
    required this.onProfileChanged,
    this.pairCode,
    this.deviceMuteUntil,
  });

  final ServerProfile profile;
  final DhKeyPair identity;
  final String deviceName;
  final Future<void> Function() onProfileChanged;
  String? pairCode;
  final int Function()? deviceMuteUntil;
  Future<void> _deviceMuteSync = Future.value();

  RclConnection? _conn;
  final _lanes = <String, Future<RclConnection?>>{};
  StreamSubscription<Push>? _terminalPushes;
  DateTime? _retryTransferLaneAt;

  static const _trackedMethods = {
    'terminal.input',
    'session.input',
    'session.key',
    'session.interrupt',
    'permission.respond',
  };

  static const _transferMethods = {
    'fs.read',
    'fs.write',
    'upload.get',
    'upload.put',
    'project.history',
    'session.events',
    'session.agent',
  };

  /// How [_conn] was made: over the server's own network, or the tunnel.
  LinkRoute? route;

  /// The address [_conn] was made to, which is the one that won the race
  /// when the server has several.
  String? routeUrl;
  LinkStatus status = LinkStatus.connecting;
  String? error;
  ServerInfo? info;
  int deviceListRevision = 0;
  List<Project> projects = [];
  final Map<String, SessionInfo> sessions = {};
  final _streamingStates = <String, Map<String, dynamic>>{};

  /// Claude Code's background sessions on the server, most recent first.
  List<BackgroundJob> jobs = [];

  /// Background sessions worth listing: unfinished ones, and ones that
  /// finished in the last day.
  List<BackgroundJob> get recentJobs {
    final since = DateTime.now().subtract(const Duration(days: 1));
    return [
      for (final j in jobs)
        if (!j.done || (j.updatedAt?.isAfter(since) ?? false)) j,
    ];
  }

  /// The agents' subscription usage on the server's accounts.
  List<AgentUsage> usage = [];

  /// Asks for the usage again now (the answers come as usage.changed too).
  Future<void> refreshUsage() async {
    final u = await call('usage.get', {'refresh': true});
    if (u is List) {
      usage = [for (final x in u) AgentUsage.fromJson(x as Map<String, dynamic>)];
      notifyListeners();
    }
  }

  Future<void>? _usageFetch;
  DateTime? _usageFetched;

  /// How often the usage is asked for while connected, and how soon after an
  /// answer it is not asked again (the panel opening).
  static const usagePollEvery = Duration(minutes: 10);
  static const _usageFresh = Duration(seconds: 30);
  Timer? _usagePoll;

  /// Asks for what the server knows of the usage; it fetches what is old by
  /// itself, and the new figures come as usage.changed / accounts.changed.
  /// A fetch under way or a fresh answer is reused; never throws.
  Future<void> fetchUsage({bool force = false}) {
    if (!connected || isGuest) return Future.value();
    final at = _usageFetched;
    if (!force && at != null && DateTime.now().difference(at) < _usageFresh) return Future.value();
    return _usageFetch ??= () async {
      try {
        final u = await call('usage.get');
        if (u is List) {
          usage = [for (final x in u) AgentUsage.fromJson(x as Map<String, dynamic>)];
          notifyListeners();
        }
      } catch (_) {
        // A server without usage.get, or a connection lost: nothing to show.
      } finally {
        _usageFetched = DateTime.now();
        _usageFetch = null;
      }
    }();
  }

  /// Keeps the usage current while connected, with no session open.
  @visibleForTesting
  void startUsagePolling() {
    _usagePoll?.cancel();
    _usagePoll = Timer.periodic(usagePollEvery, (_) => unawaited(fetchUsage(force: true)));
  }

  void _stopUsagePolling() {
    _usagePoll?.cancel();
    _usagePoll = null;
    _usageFetched = null;
  }

  /// Leaves a usage row out of (or back in) the usage view on this device.
  Future<void> setUsageHidden(String id, bool hidden) async {
    if (hidden ? !profile.hiddenUsage.add(id) : !profile.hiddenUsage.remove(id)) return;
    notifyListeners();
    await onProfileChanged();
  }

  /// Whether the server can tell the usage over time.
  bool get hasUsageHistory => (info?.usageHistory ?? false) && !isGuest;

  /// The usage of [agent] over time (of Claude [account]; null: the server's own).
  Future<List<UsageSeries>> usageHistory(String agent, String? account) async =>
      parseUsageHistory(await call('usage.history', {'agent': agent, 'account': ?account}));

  /// What the owner shares with other people (empty for a guest).
  List<ShareInfo> shares = [];

  /// Whether this device is a guest here: it came in through a share and
  /// reaches only what was shared.
  bool get isGuest => info?.guest != null;

  /// Whether the server can share, and this device may.
  bool get canShare => (info?.shares ?? false) && !isGuest;

  /// What a guest was given in [session], the most of its shares; null
  /// when it has none there (or this device is no guest).
  ShareRole? guestRole(SessionInfo? session) {
    final grants = info?.guest;
    if (grants == null || session == null) return null;
    ShareRole? best;
    for (final g in grants) {
      if ((g.project ? g.targetId == session.projectId : g.targetId == session.id) &&
          (best == null || g.role.index > best.index)) {
        best = g.role;
      }
    }
    return best;
  }

  /// Whether this device may type in [session]: always for the owner's,
  /// for a guest only where it was given more than reading.
  bool canChat(SessionInfo? session) => !isGuest || (guestRole(session)?.index ?? -1) >= ShareRole.chat.index;

  /// Whether this device has all [session] offers: approving requests, "!"
  /// commands, its terminal, its permission mode and model. Always for the
  /// owner's.
  bool fullAccess(SessionInfo? session) => !isGuest || guestRole(session) == ShareRole.full;

  /// Whether this device may start sessions in project [id] (null: a
  /// scratch session): anywhere for the owner's, for a guest only in a
  /// project it was given to take part in.
  bool canCreateIn(String? id) {
    final grants = info?.guest;
    if (grants == null) return true;
    return id != null && grants.any((g) => g.project && g.role != ShareRole.view && g.targetId == id);
  }

  /// Whether this device may start a session anywhere.
  bool get canCreate => info?.guest?.any((g) => g.project && g.role != ShareRole.view) ?? true;

  /// The shares of a session or a project.
  List<ShareInfo> sharesOf(String targetId) => [
    for (final s in shares)
      if (s.targetId == targetId) s,
  ];

  /// Shares a session or a project ([project]) for [role]; the share
  /// there already is, if any.
  Future<ShareInfo> share(String targetId, {required bool project, required ShareRole role}) async {
    final s = ShareInfo.fromJson(
      await call('share.create', {'kind': project ? 'project' : 'session', 'targetId': targetId, 'role': role.name})
          as Map<String, dynamic>,
    );
    shares = [
      for (final x in shares)
        if (x.id != s.id) x,
      s,
    ];
    notifyListeners();
    return s;
  }

  /// Ends [share]: its links stop working and its guests are disconnected.
  Future<void> unshare(ShareInfo share) async {
    await call('share.revoke', {'id': share.id});
    shares = [
      for (final x in shares)
        if (x.id != share.id) x,
    ];
    notifyListeners();
  }

  Future<void> _loadShares() async {
    if (!canShare) {
      shares = [];
      return;
    }
    try {
      shares = [for (final s in await call('share.list') as List) ShareInfo.fromJson(s as Map<String, dynamic>)];
      notifyListeners();
    } catch (e) {
      debugPrint('share.list: $e');
    }
  }

  List<Map<String, dynamic>> plugins = const [];
  List<CodingAgent> _builtins = const [];
  final _replacements = <String, CodingAgent>{};

  bool pluginEnabled(Map<String, dynamic> plugin) =>
      !isGuest && plugin['digest'] is String && profile.pluginDigests[plugin['id']] == plugin['digest'];

  Iterable<Map<String, dynamic>> get enabledPlugins => plugins.where(pluginEnabled);

  Future<void> setPluginEnabled(Map<String, dynamic> plugin, bool enabled) async {
    if (isGuest || !plugins.contains(plugin)) return;
    final id = plugin['id'] as String;
    if (enabled) {
      profile.pluginDigests[id] = plugin['digest'] as String;
    } else {
      profile.pluginDigests.remove(id);
    }
    _updateAgents();
    notifyListeners();
    await onProfileChanged();
  }

  Future<Map<String, dynamic>> pluginCall(String pluginId, String action, Map<String, dynamic> input) async {
    final plugin = enabledPlugins.where((p) => p['id'] == pluginId).firstOrNull;
    if (plugin == null || !(plugin['actions'] as List? ?? const []).contains(action)) {
      throw StateError('활성화된 플러그인 작업을 찾을 수 없습니다.');
    }
    final result = await call('plugin.call', {
      'id': pluginId,
      'digest': plugin['digest'],
      'action': action,
      'input': input,
    });
    if (!enabledPlugins.any((p) => p['id'] == pluginId && p['digest'] == plugin['digest'])) {
      throw StateError('플러그인이 비활성화되었습니다.');
    }
    return result as Map<String, dynamic>;
  }

  // Keep built-in positions when replacing agents. First installed replacement
  // wins, and other enabled handlers remain available by their own IDs.
  void _updateAgents() {
    _replacements.clear();
    final extra = <CodingAgent>[];
    for (final plugin in enabledPlugins) {
      for (final entry in (plugin['agents'] as List? ?? const []).whereType<Map<String, dynamic>>()) {
        if (entry['id'] is! String) continue;
        final agent = CodingAgent.fromJson(entry);
        final target = entry['replaces'];
        if (agent.installed &&
            target is String &&
            !_replacements.containsKey(target) &&
            _builtins.any((a) => a.id == target)) {
          _replacements[target] = agent;
        } else {
          extra.add(agent);
        }
      }
    }
    agents = [for (final a in _builtins) _replacements[a.id] ?? a, ...extra];
  }

  String preferredAgent(String id) => _replacements[id]?.id ?? id;

  /// The coding agents offered on this device.
  List<CodingAgent> agents = [];

  /// The installed ones in this device's order, hidden ones too.
  List<CodingAgent> get orderedAgents => orderedBy(agents.where((a) => a.installed), profile.agentOrder, (a) => a.id);

  /// The ones offered for a new session: not hidden on this device (all of
  /// them, should every installed one be hidden).
  List<CodingAgent> get installedAgents {
    final all = orderedAgents;
    final shown = [
      for (final a in all)
        if (!agentHidden(a.id)) a,
    ];
    return shown.isEmpty ? all : shown;
  }

  bool agentHidden(String id) => profile.hiddenAgents.contains(id);

  Future<void> setAgentHidden(String id, bool hidden) async {
    if (hidden ? !profile.hiddenAgents.add(id) : !profile.hiddenAgents.remove(id)) return;
    notifyListeners();
    await onProfileChanged();
  }

  Future<void> setAgentOrder(List<String> ids) async {
    profile.agentOrder = reordered(profile.agentOrder, ids);
    notifyListeners();
    await onProfileChanged();
  }

  Future<void> setAccountOrder(List<String> ids) async {
    profile.accountOrder = reordered(profile.accountOrder, ids);
    notifyListeners();
    await onProfileChanged();
  }

  CodingAgent? agentById(String? id) => agents.where((a) => a.id == (id ?? 'claude')).firstOrNull;

  /// Picks the agent of session [id], before it has started.
  Future<void> setAgent(String id, String agent) async {
    agent = _newAgent(agent);
    final s = SessionInfo.fromJson(await call('session.setAgent', {'id': id, 'agent': agent}) as Map<String, dynamic>);
    sessions[s.id] = s;
    _controllers[s.id]?.updateInfo(s);
    notifyListeners();
  }

  /// The Claude accounts on the server.
  late final accounts = Accounts(
    call: (method, [params]) => call(method, params),
    changed: notifyListeners,
    order: () => profile.accountOrder,
    usageAuto: () => info?.claudeUsageAuto ?? true,
  );

  /// Whether the server keeps several Claude accounts and this device may
  /// manage them.
  bool get hasAccounts => (info?.accounts ?? false) && !isGuest;

  /// Whether the server lets accounts be marked with a badge.
  bool get canBadgeAccounts => hasAccounts && (info?.accountBadges ?? false);
  bool get canColorBadges => canBadgeAccounts && (info?.accountBadgeColors ?? false);

  /// The badge for [s]'s icon: only a Claude session's, once there are
  /// several accounts.
  String? badgeOf(SessionInfo s) => s.claude ? accounts.badgeOf(s.account) : null;

  /// What the badge of [s] says to a screen reader.
  String? badgeLabelOf(SessionInfo s) => badgeOf(s) == null ? null : accounts.nameOf(s.account);

  Future<void> _loadAccounts() async {
    if (!hasAccounts) return accounts.clear();
    try {
      await accounts.refresh();
    } catch (e) {
      debugPrint('account.list: $e');
    }
  }

  /// Has session [id] run on Claude account [account]. A running one starts
  /// again for it, which [restart] agrees to.
  Future<void> setSessionAccount(String id, String account, {bool restart = false}) async {
    final s = SessionInfo.fromJson(
      await call('session.setAccount', {'id': id, 'account': account, if (restart) 'restart': true})
          as Map<String, dynamic>,
    );
    sessions[s.id] = s;
    _controllers[s.id]?.updateInfo(s);
    notifyListeners();
  }

  /// Plain shells running on the server, oldest first.
  List<ShellInfo> shells = [];

  List<ShellInfo> shellsOf(String projectId) => [
    for (final s in shells)
      if (s.projectId == projectId) s,
  ];

  /// Starts a shell in [project]'s folder.
  Future<ShellInfo> openShell(Project project) async {
    final s = ShellInfo.fromJson(await call('shell.open', {'projectId': project.id}) as Map<String, dynamic>);
    if (!shells.any((x) => x.id == s.id)) shells = [...shells, s];
    notifyListeners();
    return s;
  }

  /// Ends [shell] and what runs in it.
  Future<void> closeShell(ShellInfo shell) async {
    await call('shell.close', {'id': shell.id});
    _dropShells({shell.id});
    notifyListeners();
  }

  /// The shells each session's terminal panel runs (session id → shell
  /// ids, oldest first).
  final Map<String, List<String>> _sessionShells = {};

  /// The shells open for session [sessionId] that still run, oldest first.
  List<ShellInfo> sessionShellsOf(String sessionId) {
    final ids = _sessionShells[sessionId] ?? const [];
    return [for (final id in ids) ?shells.where((s) => s.id == id).firstOrNull];
  }

  /// The shell for session [sessionId]'s terminal: the first one still
  /// open, or a new one in [cwd].
  Future<ShellInfo> sessionShell(String sessionId, String cwd) async =>
      sessionShellsOf(sessionId).firstOrNull ?? await newSessionShell(sessionId, cwd);

  /// Opens one more shell for session [sessionId], in [cwd].
  Future<ShellInfo> newSessionShell(String sessionId, String cwd) async {
    final s = ShellInfo.fromJson(await call('shell.open', {'cwd': cwd}) as Map<String, dynamic>);
    if (!shells.any((x) => x.id == s.id)) shells = [...shells, s];
    (_sessionShells[sessionId] ??= []).add(s.id);
    notifyListeners();
    return s;
  }

  /// The terminal of [shell].
  SessionController shellTerminal(ShellInfo shell) =>
      _controllers.putIfAbsent(shell.terminalId, () => SessionController(this, shell.terminalId, null));

  void _setShells(List<ShellInfo> list) {
    final ids = {for (final s in list) s.id};
    _dropShells({
      for (final s in shells)
        if (!ids.contains(s.id)) s.id,
    });
    shells = list;
  }

  void _dropShells(Set<String> ids) {
    shells = [
      for (final s in shells)
        if (!ids.contains(s.id)) s,
    ];
    for (final id in ids) {
      _controllers.remove('shell:$id')?.markRemoved();
    }
  }

  /// The terminal of background session [job], through `claude attach`.
  SessionController jobTerminal(BackgroundJob job) =>
      _controllers.putIfAbsent(job.terminalId, () => SessionController(this, job.terminalId, null));
  final Map<String, SessionController> _controllers = {};

  /// Removes background session [job] (`claude rm`).
  Future<void> removeJob(BackgroundJob job) async {
    await call('job.remove', {'id': job.id});
    jobs = [
      for (final j in jobs)
        if (j.id != job.id) j,
    ];
    _controllers.remove(job.terminalId)?.markRemoved();
    notifyListeners();
  }

  late final ports = PortForwarder((method, [params]) => call(method, params));
  bool _disposed = false;
  bool _connecting = false;
  int _attempt = 0;
  Timer? _retry;
  RclConnection? _probing;

  /// Whether the app is in front. A server the user is looking at is
  /// retried every couple of seconds instead of backing off.
  bool focused = true;
  StreamSubscription<Push>? _sub;

  /// Fired for permission requests, for sessions the user is not looking at.
  final _alerts = StreamController<PermissionRequest>.broadcast();
  Stream<PermissionRequest> get alerts => _alerts.stream;

  /// What the server says sessions want the user to know (a turn done, a
  /// question, a permission request, an error), for the app to notify.
  final _sessionAlerts = StreamController<SessionAlert>.broadcast();
  Stream<SessionAlert> get sessionAlerts => _sessionAlerts.stream;

  /// Request ids as they are answered, here or anywhere else.
  final _resolved = StreamController<String>.broadcast();
  Stream<String> get resolved => _resolved.stream;

  bool get connected => status == LinkStatus.connected;

  /// The connection calls go over now, compared by identity: a reply
  /// awaited on one since replaced may never come.
  Object? get link => _conn;

  List<SessionInfo> sessionsOf(String? projectId) {
    final l =
        sessions.values.where((s) => !s.archived && (projectId == null ? s.scratch : s.projectId == projectId)).toList()
          ..sort((a, b) => (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0)));
    return l;
  }

  /// Projects, the one whose sessions were active most recently first; a
  /// project with none goes by when it was added.
  List<Project> get projectsByActivity {
    final last = <String, DateTime>{};
    for (final s in sessions.values) {
      final t = s.lastActiveAt, id = s.projectId;
      if (s.archived || t == null || id == null) continue;
      if (last[id]?.isAfter(t) ?? false) continue;
      last[id] = t;
    }
    DateTime at(Project p) => last[p.id] ?? p.createdAt ?? DateTime(0);
    return [...projects]..sort((a, b) => at(b).compareTo(at(a)));
  }

  /// Archived sessions of every project, most recent first.
  List<SessionInfo> get archivedSessions =>
      sessions.values.where((s) => s.archived).toList()
        ..sort((a, b) => (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0)));

  List<SessionInfo> get waitingSessions => sessions.values.where((s) => s.state == SessionState.waiting).toList();

  void start() => _connect();

  /// The home screen's tabs and splits for this server (a PaneLayout).
  /// Kept here, since the connection outlives the screen: switching back
  /// to this server shows what was open.
  Object? layout;

  /// What the screens remember about this server while the app runs
  /// (projects folded in the sidebar, terminal panels open), by name, for
  /// the same reason as [layout].
  final Map<String, Object> memory = {};

  /// Whether the last session shown has been opened again since the app
  /// started, or something else was opened first.
  bool restored = false;

  /// Records [id] as the session shown, to open again next time.
  void rememberSession(String? id) {
    if (id == null || id == profile.lastSession) return;
    profile.lastSession = id;
    unawaited(onProfileChanged());
  }

  /// Checks the socket or reconnects when the app returns to the foreground.
  void wake() {
    if (_disposed) return;
    if (connected) {
      final c = _conn;
      if (c != null && _probing != c) unawaited(_checkConnection(c));
    } else if (!_connecting && status != LinkStatus.rejected) {
      _retry?.cancel();
      _attempt = 0;
      _connect();
    }
  }

  Future<void> _checkConnection(RclConnection c) async {
    _probing = c;
    final asked = DateTime.now();
    try {
      await c.call('server.info', null, const Duration(seconds: 8));
    } catch (_) {
      if (_disposed || !focused) return;
      // Slow, not gone: the answer is behind other output on a slow link.
      if (!c.isClosed && c.lastReceived.isAfter(asked)) return;
      if (_conn == c) {
        _onDisconnected(c);
        c.close().ignore();
      }
      if (_conn == null) wake();
    } finally {
      if (_probing == c) _probing = null;
    }
  }

  Future<void> _connect() async {
    if (_disposed || _connecting || _conn != null) return;
    _connecting = true;
    status = LinkStatus.connecting;
    notifyListeners();
    try {
      if (profile.local) {
        final u = await LocalServer.url();
        if (u != null && u != profile.url) {
          profile.url = u;
          await onProfileChanged();
        }
      }
      final c = await _dial(profile.url);
      _onConnected(c.conn, c.route, c.url);
    } on HandshakeRejected catch (e) {
      status = LinkStatus.rejected;
      error = e.reason;
      notifyListeners();
    } catch (e) {
      // The quick tunnel may have moved; ask the rendezvous where to.
      final moved = await _lookupMoved();
      if (moved != null) {
        try {
          final c = await _dial(moved, direct: const []);
          profile.url = moved;
          await onProfileChanged();
          _onConnected(c.conn, c.route, c.url);
          _connecting = false;
          return;
        } catch (_) {}
      }
      status = LinkStatus.offline;
      error = _describe(e);
      notifyListeners();
      _scheduleRetry();
    } finally {
      _connecting = false;
    }
  }

  /// Connects through the tunnel at [url] and, when the server has
  /// addresses on its own network, to those too (see [dialBoth]). A browser
  /// and this computer's own server have no such addresses to use.
  Future<Dialed<RclConnection>> _dial(String url, {List<String>? direct}) => dialBoth<RclConnection>(
    tunnelUrl: url,
    direct: kIsWeb || profile.local ? const [] : (direct ?? profile.direct),
    dial: (u, timeout) => RclConnection.connect(
      baseUrl: u,
      key: identity,
      serverKey: profile.serverKey,
      deviceName: deviceName,
      pairCode: profile.paired ? null : pairCode,
      separateStreams: true,
      app: 'remote-cl/${kIsWeb ? 'web' : Platform.operatingSystem}',
      timeout: timeout,
    ),
    close: (c) => c.close().ignore(),
  );

  Future<String?> _lookupMoved() async {
    final base = profile.rendezvous;
    // A browser reaches the server at the address its page came from.
    if (kIsWeb || profile.local || base == null || base.isEmpty || profile.serverId.isEmpty) return null;
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(
        Uri.parse('${base.replaceAll(RegExp(r'/+$'), '')}/v1/servers/${profile.serverId}'),
      );
      final resp = await req.close().timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final j = jsonDecode(await resp.transform(utf8.decoder).join()) as Map<String, dynamic>;
      final url = j['url'] as String?;
      return url != null && url != profile.url ? url : null;
    } catch (_) {
      return null;
    }
  }

  String _describe(Object e) {
    if (e is SocketException) return 'Cannot reach the server (${e.message})';
    if (e is TimeoutException) return 'The server did not answer in time';
    return e.toString();
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _attempt++;
    // A transfer waits for the connection, in front or not.
    final secs = focused || _transfers > 0 ? 2 : min(30, pow(2, min(_attempt, 5)).toInt());
    _retry = Timer(Duration(seconds: secs), _connect);
  }

  Future<void> _onConnected(RclConnection c, LinkRoute how, String url) async {
    if (_disposed) {
      c.close().ignore();
      return;
    }
    _conn = c;
    route = how;
    routeUrl = url;
    _attempt = 0;
    error = null;
    _sub = c.pushes.listen(_onPush);
    unawaited(c.done.then((_) => _onDisconnected(c)));
    try {
      if (!profile.paired) {
        profile.paired = true;
        pairCode = null;
        await onProfileChanged();
      }
      info = ServerInfo.fromJson(await c.call('server.info') as Map<String, dynamic>);
      var changed = _learnDirect(info!);
      if (info!.hostname.isNotEmpty && profile.name != info!.hostname) {
        profile.name = info!.hostname;
        changed = true;
      }
      if (changed) await onProfileChanged();
      await refresh();
      if (_disposed || _conn != c) return;
      unawaited(_loadShares());
      unawaited(_loadAccounts());
      status = LinkStatus.connected;
      startUsagePolling();
      notifyListeners();
      for (final ctl in _controllers.values) {
        // Background session terminals have no timeline to load.
        if (!ctl.id.startsWith('job:')) unawaited(ctl.resync());
        // A new connection starts with no terminal attached.
        ctl.reattachTerminal();
      }
      unawaited(_registerPush());
    } catch (e) {
      error = _describe(e);
      await c.close();
    }
  }

  /// Remembers the addresses the server says it has on its own network,
  /// which are only told to an owner's device: nothing from a guest's
  /// connection, nor from a server that does not say, changes them.
  bool _learnDirect(ServerInfo i) {
    final d = i.direct;
    if (d == null || i.guest != null || profile.local || listEquals(d, profile.direct)) return false;
    profile.direct = d;
    return true;
  }

  Future<void> _registerPush() async {
    if (info?.pushEnabled != true) return;
    await syncDeviceMute();
    final token = await PushRegistration.token();
    if (token == null) return;
    try {
      await call('push.register', {'token': token.token, 'sandbox': token.sandbox});
    } catch (e) {
      debugPrint('push.register: $e');
    }
  }

  void _onDisconnected(RclConnection c) {
    if (_conn != c) return;
    _sub?.cancel();
    _conn = null;
    _closeLanes();
    route = null;
    routeUrl = null;
    _stopUsagePolling();
    ports.dropStreams();
    if (_disposed) return;
    status = LinkStatus.offline;
    error ??= 'Disconnected';
    notifyListeners();
    _scheduleRetry();
  }

  /// TCP ports listening on the server.
  Future<List<ListeningPort>> listPorts() async => [
    for (final p in await call('port.list') as List) ListeningPort.fromJson(p as Map<String, dynamic>),
  ];

  /// Where [port] on the server opens from this device: directly for this
  /// Mac's own sailboat, otherwise through a forwarded port.
  Future<Uri> portUrl(int port, {String path = '/'}) async {
    ports.markOpened(port);
    final local = profile.local ? port : await ports.forward(port);
    return Uri(scheme: 'http', host: profile.local ? 'localhost' : '127.0.0.1', port: local, path: path);
  }

  /// Sets how long a session may sit idle before its Claude is stopped
  /// (0: never), for every device.
  Future<void> setIdleStop(int minutes) async {
    info = ServerInfo.fromJson(await call('server.setIdleStop', {'minutes': minutes}) as Map<String, dynamic>);
    notifyListeners();
  }

  /// Has the server ask Claude Code for its accounts' usage on its own, or
  /// only when refreshed by hand, for every device.
  Future<void> setClaudeUsageAuto(bool enabled) async {
    info = ServerInfo.fromJson(await call('server.setClaudeUsageAuto', {'enabled': enabled}) as Map<String, dynamic>);
    notifyListeners();
  }

  /// Turns the server's Docker mode on or off, for every device: sessions
  /// made from then on run in containers built from their projects'
  /// Sailfiles.
  Future<void> setDockerMode(bool enabled) async {
    info = ServerInfo.fromJson(await call('server.setDockerMode', {'enabled': enabled}) as Map<String, dynamic>);
    notifyListeners();
  }

  /// Sets how long a stopped Docker session's container is kept before
  /// the server removes it (0: with the session), for every device.
  Future<void> setContainerRetention(int minutes) async {
    info = ServerInfo.fromJson(
      await call('server.setContainerRetention', {'minutes': minutes}) as Map<String, dynamic>,
    );
    notifyListeners();
  }

  /// The Sailfiles a project can start from.
  Future<List<SailTemplate>> sailTemplates() async => [
    for (final t in await call('sailfile.templates') as List) SailTemplate.fromJson(t as Map<String, dynamic>),
  ];

  /// A project's Sailfile; null when it has none.
  Future<String?> sailfile(String projectId) async {
    final r = await call('sailfile.get', {'projectId': projectId}) as Map<String, dynamic>;
    return r['exists'] == true ? r['content'] as String? ?? '' : null;
  }

  Future<void> putSailfile(String projectId, String content) =>
      call('sailfile.put', {'projectId': projectId, 'content': content});

  /// Where clones and new projects go on the server (made if missing);
  /// empty goes back to its config's folder.
  Future<void> setProjectsDir(String path) async {
    info = ServerInfo.fromJson(await call('server.setProjectsDir', {'path': path}) as Map<String, dynamic>);
    notifyListeners();
  }

  /// Names the server for every device; an empty name means its hostname.
  Future<void> renameServer(String name) => call('server.rename', {'name': name});

  Future<void> refresh() async {
    final c = _conn;
    Future<dynamic> optionalList(String method) async {
      try {
        return await call(method);
      } on RpcException {
        return const [];
      }
    }

    final [ps as List, ss as List, jobList as List, u, a, shellList as List, catalog] = await Future.wait([
      call('project.list'),
      call('session.list', {'archived': true}),
      optionalList('job.list'),
      optionalList('usage.get'),
      optionalList('agent.list'),
      optionalList('shell.list'),
      if (!isGuest) optionalList('plugin.list') else Future<dynamic>.value(),
    ], eagerError: true);
    if (_disposed || _conn != c) return;
    projects = [for (final p in ps) Project.fromJson(p as Map<String, dynamic>)];
    _streamingStates.clear();
    sessions
      ..clear()
      ..addEntries([
        for (final s in ss) MapEntry((s as Map<String, dynamic>)['id'] as String, SessionInfo.fromJson(s)),
      ]);
    for (final ctl in _controllers.values) {
      final s = sessions[ctl.id];
      if (s != null) ctl.updateInfo(s);
    }
    jobs = [for (final j in jobList) BackgroundJob.fromJson(j as Map<String, dynamic>)];
    usage = [
      if (u is List)
        for (final x in u) AgentUsage.fromJson(x as Map<String, dynamic>),
    ];
    plugins = [
      if (catalog case {'plugins': final List entries})
        for (final p in entries.whereType<Map<String, dynamic>>())
          if (p['apiVersion'] == 1 && p['id'] is String && p['digest'] is String && (p['digest'] as String).isNotEmpty)
            p,
    ];
    _builtins = [
      if (a is List)
        for (final x in a) CodingAgent.fromJson(x as Map<String, dynamic>),
    ];
    _updateAgents();
    _setShells([for (final s in shellList) ShellInfo.fromJson(s as Map<String, dynamic>)]);
    notifyListeners();
  }

  Future<RclConnection?> _openLane(RclConnection parent, String url, String token, String lane) async {
    final RclConnection c;
    try {
      c = await RclConnection.connect(
        baseUrl: url,
        key: identity,
        serverKey: profile.serverKey,
        deviceName: deviceName,
        parent: token,
        lane: lane,
        timeout: const Duration(seconds: 5),
      );
    } catch (_) {
      if (lane == 'transfer' && _conn == parent && !_disposed) {
        _retryTransferLaneAt = DateTime.now().add(const Duration(seconds: 30));
      }
      // An intermediary can reject additional connections. This parent
      // continues to work with the original single-socket protocol.
      return null;
    }
    if (_disposed || _conn != parent) {
      c.close().ignore();
      return null;
    }
    if (lane == 'terminal') _terminalPushes = c.pushes.listen(_onPush);
    unawaited(
      c.done.then((_) {
        if (_conn != parent || _disposed) return;
        _lanes.remove(lane);
        if (lane == 'terminal') {
          _terminalPushes?.cancel();
          _terminalPushes = null;
          for (final ctl in _controllers.values) {
            ctl.reattachTerminal();
          }
        }
      }),
    );
    return c;
  }

  void _closeLanes() {
    _terminalPushes?.cancel();
    _terminalPushes = null;
    for (final opening in _lanes.values) {
      opening.then((c) => c?.close()).ignore();
    }
    _lanes.clear();
    _retryTransferLaneAt = null;
  }

  Future<dynamic> _callOperation(RclConnection c, String method, Object? params, Duration timeout) async {
    final id = newOperationId();
    try {
      return await c.callOperation(id, method, params, timeout);
    } catch (e) {
      if (e is! SocketException && e is! TimeoutException) rethrow;
      // The operation may have happened before the response was lost.
      // Recover its receipt through a read-only RPC after reconnecting.
      Map? receipt;
      try {
        await _linkBack(e, null, patience: const Duration(seconds: 10));
        receipt = await _conn?.call('operation.status', {'id': id}, const Duration(seconds: 5)) as Map?;
      } catch (_) {
        // Unknown also covers a server that restarted or lost the receipt.
      }
      if (receipt?['state'] == 'done') {
        final response = receipt!['response'] as Map;
        final failure = response['error'];
        if (failure is Map) throw RpcException(failure['code'] as String, failure['message'] as String);
        return response['result'];
      }
      throw RpcException('outcome_unknown', '연결이 끊겨 서버가 요청을 처리했는지 확인할 수 없습니다.');
    }
  }

  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    final c = _conn;
    if (c == null) throw const SocketException('Not connected');
    final token = c.welcome['streamSession'];
    if (token is String && _trackedMethods.contains(method)) return _callOperation(c, method, params, timeout);
    final url = routeUrl;
    final lane = switch (method) {
      'terminal.attach' || 'terminal.detach' => 'terminal',
      _ when _transferMethods.contains(method) => 'transfer',
      _ => null,
    };
    if (lane == null || token is! String || url == null) return c.call(method, params, timeout);
    final retryAt = _retryTransferLaneAt;
    if (lane == 'transfer' && retryAt != null && !DateTime.now().isBefore(retryAt)) {
      _retryTransferLaneAt = null;
      _lanes.remove(lane);
    }
    final extra = await _lanes.putIfAbsent(lane, () => _openLane(c, url, token, lane));
    if (_conn != c || _disposed) throw const SocketException('Not connected');
    return (extra ?? c).call(method, params, timeout);
  }

  void _onPush(Push p) {
    final d = p.data;
    switch (p.event) {
      case 'session.state':
        final state = d as Map<String, dynamic>;
        final s = SessionInfo.fromJson(state);
        final previous = _streamingStates.remove(s.id);
        if (s.streaming?.isNotEmpty == true) _streamingStates[s.id] = state;
        sessions[s.id] = s;
        _controllers[s.id]?.updateInfo(s);
        // The active transcript gets every chunk. Server-wide views only
        // need a rebuild when the state around its reply also changed.
        if (previous == null || !sameSessionMetadata(previous, state)) notifyListeners();
      case 'session.removed':
        final id = (d as Map)['id'] as String;
        sessions.remove(id);
        _streamingStates.remove(id);
        _controllers.remove(id)?.markRemoved();
        notifyListeners();
      case 'usage.changed':
        usage = [for (final u in d as List) AgentUsage.fromJson(u as Map<String, dynamic>)];
        notifyListeners();
      case 'shells.changed':
        _setShells([for (final s in d as List) ShellInfo.fromJson(s as Map<String, dynamic>)]);
        notifyListeners();
      case 'jobs.changed':
        jobs = [for (final j in d as List) BackgroundJob.fromJson(j as Map<String, dynamic>)];
        notifyListeners();
      case 'projects.changed':
        projects = [for (final x in d as List) Project.fromJson(x as Map<String, dynamic>)];
        notifyListeners();
      case 'session.event':
        final m = d as Map<String, dynamic>;
        _controllers[m['sessionId']]?.addEvents([
          for (final e in m['events'] as List) TimelineEvent.fromJson(e as Map<String, dynamic>),
        ]);
      case 'permission.request':
        final r = PermissionRequest.fromJson(d as Map<String, dynamic>);
        _controllers[r.sessionId]?.addPending(r);
        _alerts.add(r);
      case 'permission.resolved':
        final m = d as Map<String, dynamic>;
        _controllers[m['sessionId']]?.removePending(m['requestId'] as String);
        _resolved.add(m['requestId'] as String);
      case 'terminal.data':
        final t = d is TerminalData ? d : TerminalData.fromJson(d as Map<String, dynamic>);
        _controllers[t.sessionId]?.onTerminalData(t);
      case 'port.data':
        final m = d as Map<String, dynamic>;
        ports.onData(m['stream'] as String, base64Decode(m['data'] as String? ?? ''));
      case 'port.closed':
        ports.onClosed((d as Map)['stream'] as String);
      case 'alert':
        final a = SessionAlert.fromJson(d as Map<String, dynamic>);
        if (a != null) _sessionAlerts.add(a);
      case 'session.btw':
        final m = d as Map<String, dynamic>;
        _controllers[m['sessionId']]?.updateBtw(Btw.fromJson(m['btw'] as Map<String, dynamic>));
      case 'shares.changed':
        shares = [for (final s in d as List) ShareInfo.fromJson(s as Map<String, dynamic>)];
        notifyListeners();
      case 'accounts.changed':
        accounts.apply(d);
      case 'devices.changed':
        deviceListRevision++;
        notifyListeners();
      case 'server.info':
        info = ServerInfo.fromJson(d as Map<String, dynamic>);
        final u = info!.publicUrl;
        var changed = _learnDirect(info!);
        if (u != null && u.isNotEmpty && u != profile.url && u.startsWith('https://')) {
          profile.url = u;
          changed = true;
        }
        if (info!.hostname.isNotEmpty && info!.hostname != profile.name) {
          profile.name = info!.hostname;
          changed = true;
        }
        if (changed) unawaited(onProfileChanged());
        notifyListeners();
    }
  }

  /// The controller for a session, created on first use. Controllers stay
  /// subscribed while the app runs, so switching back is instant.
  SessionController controller(String id) {
    return _controllers.putIfAbsent(id, () {
      final ctl = SessionController(this, id, sessions[id]);
      if (connected) unawaited(ctl.resync());
      return ctl;
    });
  }

  // Convenience wrappers.

  String _newAgent(String id) {
    final selected = preferredAgent(id);
    if (selected.contains('.') && !agents.any((a) => a.id == selected && a.installed)) {
      throw StateError('플러그인 에이전트가 비활성화되었거나 설치되지 않았습니다.');
    }
    return selected;
  }

  Future<SessionInfo> createSession({
    String? projectId,
    String? title,
    String? permissionMode,
    String? model,
    String? prompt,
    bool? worktree,
    String? worktreeName,
    bool lazy = false,
    String? agent,
  }) async {
    agent = _newAgent(agent ?? 'claude');
    final r = await call('session.create', {
      if (agent != 'claude') 'agent': agent,
      if (projectId != null) 'projectId': projectId,
      if (title != null && title.isNotEmpty) 'title': title,
      if (permissionMode != null && permissionMode.isNotEmpty) 'permissionMode': permissionMode,
      if (model != null && model.isNotEmpty) 'model': model,
      if (prompt != null && prompt.isNotEmpty) 'prompt': prompt,
      'worktree': ?worktree,
      if (worktreeName != null && worktreeName.isNotEmpty) 'worktreeName': worktreeName,
      if (lazy) 'lazy': true,
    }, const Duration(minutes: 2));
    final s = SessionInfo.fromJson(r as Map<String, dynamic>);
    sessions[s.id] = s;
    notifyListeners();
    return s;
  }

  /// Makes a new session of [agent] that goes on with session [id]'s conversation; session [id] stays.
  Future<SessionInfo> convertSession(String id, String agent) async {
    final r = await call('session.convert', {'id': id, 'agent': agent}, const Duration(minutes: 2));
    final s = SessionInfo.fromJson(r as Map<String, dynamic>);
    sessions[s.id] = s;
    notifyListeners();
    return s;
  }

  Future<Project> addProject(String path, {String? name, bool create = false}) async {
    final r = await call('project.add', {'path': path, if (name != null) 'name': name, 'create': create});
    return Project.fromJson(r as Map<String, dynamic>);
  }

  Future<Project> cloneProject({String? url, String? repo, String? name}) async {
    final r = await call('project.clone', {
      'url': ?url,
      'repo': ?repo,
      if (name != null && name.isNotEmpty) 'name': name,
    }, const Duration(minutes: 11));
    return Project.fromJson(r as Map<String, dynamic>);
  }

  bool doNotDisturbForSession(String id) {
    final session = sessions[id];
    return muteActive(info?.muteUntil ?? 0) ||
        muteActive(session?.muteUntil ?? 0) ||
        (projectById(session?.projectId)?.doNotDisturb ?? false);
  }

  Future<void> setMute(String scope, int minutes, {String? id}) =>
      call('notifications.setMute', {'scope': scope, 'id': ?id, 'minutes': minutes});

  // Calls on a connection can finish out of order. Keep device updates in
  // order, using the latest app preference when each queued update runs.
  Future<void> syncDeviceMute() => _deviceMuteSync = _deviceMuteSync.then((_) async {
    if (!connected || info?.pushEnabled != true || deviceMuteUntil == null) return;
    final until = deviceMuteUntil!();
    try {
      await call('notifications.setMute', {'scope': 'device', 'until': until});
    } catch (e) {
      debugPrint('notifications.setMute: $e');
    }
  });

  Future<Project> updateProject(String id, {String? name, bool? alwaysWorktree, bool? doNotDisturb}) async {
    final r = await call('project.update', {
      'id': id,
      'name': ?name,
      'alwaysWorktree': ?alwaysWorktree,
      'doNotDisturb': ?doNotDisturb,
    });
    final project = Project.fromJson(r as Map<String, dynamic>);
    if (doNotDisturb != null && project.doNotDisturb != doNotDisturb) {
      throw RpcException('unsupported', '이 서버는 프로젝트별 방해 금지를 지원하지 않습니다');
    }
    return project;
  }

  Future<GitHubStatus> githubStatus() async =>
      GitHubStatus.fromJson(await call('github.status') as Map<String, dynamic>);

  Future<List<GitHubOwner>> githubOwners() async => [
    for (final o in await call('github.owners') as List) GitHubOwner.fromJson(o as Map<String, dynamic>),
  ];

  /// One page of [owner]'s repositories, and whether there are more.
  Future<(List<GitHubRepo>, bool)> githubRepos(GitHubOwner owner, {String query = '', int page = 1}) async {
    final r = await call('github.repos', {
      'kind': owner.kind,
      'owner': ?owner.login,
      if (query.isNotEmpty) 'query': query,
      'page': page,
    }) as Map<String, dynamic>;
    return (
      [for (final x in r['repos'] as List) GitHubRepo.fromJson(x as Map<String, dynamic>)],
      r['more'] as bool? ?? false,
    );
  }

  Project? projectById(String? id) => id == null ? null : projects.where((p) => p.id == id).firstOrNull;

  Future<FsListing> listDir(String path, {bool hidden = false, bool dirsOnly = false}) async {
    final result = await call('fs.list', {'path': path, 'showHidden': hidden, if (dirsOnly) 'dirsOnly': true});
    return FsListing.fromJson(result as Map<String, dynamic>);
  }

  /// How long a transfer waits for a lost connection before it gives up,
  /// in time the app runs: a phone that held the app still for an hour
  /// has not used any of it.
  Duration transferPatience = const Duration(minutes: 3);

  static const _transferTick = Duration(seconds: 1);

  /// How often one piece is asked for before the transfer gives up: a
  /// connection that breaks under the same piece every time will again.
  static const _pieceTries = 8;

  /// The pieces of transfers under way.
  int _transfers = 0;

  bool get _up => connected && !(_conn?.isClosed ?? false);

  /// Runs [piece], one step of a transfer, again when the connection went
  /// from under it, once that is back: the transfer goes on where it was
  /// instead of failing. What the server answers, an error too, ends it.
  /// [onWait] learns when the wait starts (true) and ends; a wait ends
  /// early when [stop] says so, for [piece] to end the transfer itself.
  Future<T> held<T>(Future<T> Function() piece, {void Function(bool waiting)? onWait, bool Function()? stop}) async {
    _transfers++;
    try {
      for (var tries = 1; ; tries++) {
        final link = _conn;
        try {
          return await piece();
        } on RpcException {
          rethrow;
        } catch (e) {
          final lost =
              e is SocketException || e is TimeoutException || (link != null && (link.isClosed || link != _conn));
          if (!lost || tries >= _pieceTries || _disposed) rethrow;
          onWait?.call(true);
          try {
            await _linkBack(e, stop);
          } finally {
            onWait?.call(false);
          }
        }
      }
    } finally {
      _transfers--;
    }
  }

  /// Completes when the connection is up again; with [cause] when it is
  /// not coming back, or not in time.
  Future<void> _linkBack(Object cause, bool Function()? stop, {Duration? patience}) {
    final done = Completer<void>();
    var waited = Duration.zero;
    void look() {
      if (done.isCompleted) return;
      if (_disposed || status == LinkStatus.rejected) {
        done.completeError(cause);
      } else if (_up || (stop?.call() ?? false)) {
        done.complete();
      } else if (waited >= (patience ?? transferPatience)) {
        done.completeError(cause);
      }
    }

    look();
    if (done.isCompleted) return done.future;
    wake();
    addListener(look);
    final tick = Timer.periodic(_transferTick, (_) {
      waited += _transferTick;
      look();
    });
    return done.future.whenComplete(() {
      tick.cancel();
      removeListener(look);
    });
  }

  /// A server file, in pieces; [progress] learns how far it is, and how
  /// fast it goes, after each. [session]: the session it is read for, which
  /// lets a guest with full access there read it.
  Future<Uint8List> readFile(
    String path, {
    void Function(TransferProgress at)? progress,
    int? maxBytes,
    void Function(Uint8List head, int size)? inspectHead,
    String? session,
  }) async => (await _fetch(path, progress: progress, maxBytes: maxBytes, inspectHead: inspectHead, session: session)).bytes!;

  /// Downloads a server file to keep. What comes is kept on disk where the
  /// device has a place for it: the download goes on from there if it
  /// broke off the last time, and the file is the caller's when done.
  Future<Downloaded> download(String path, {void Function(TransferProgress at)? progress, String? session}) async =>
      _fetch(path, progress: progress, part: await DownloadPart.open(profile.serverId, path), session: session);

  Future<Downloaded> _fetch(
    String path, {
    void Function(TransferProgress at)? progress,
    int? maxBytes,
    void Function(Uint8List head, int size)? inspectHead,
    DownloadPart? part,
    String? session,
  }) async {
    final out = BytesBuilder(copy: false);
    final meter = TransferMeter();
    int have() => part?.length ?? out.length;
    // The file that what is here is of: its size, and when it last changed
    // where the server tells. Looked at again after a wait, long or short:
    // the file may be another by now, and its pieces do not go together.
    // While pieces keep coming it is not, so a log still being written
    // downloads to where it has got to.
    var size = part?.size ?? 0;
    var modTime = part?.modTime;
    var check = have() > 0;
    if (check) meter.resumed(have());
    Future<void> startOver() async {
      check = false;
      out.clear();
      await part?.drop();
      meter.resumed(0);
    }

    var keep = true;
    // Adapt piece size after seeing how fast the transfer progresses.
    double? speed;
    try {
      for (;;) {
        final Map r;
        try {
          r = await held(
            () => call('fs.read', {
              'path': path,
              'offset': have(),
              'limit': pieceFor(speed, most: 4 << 20, unknown: firstPiece),
              'sessionId': ?session,
            }, const Duration(minutes: 2)),
            onWait: (waiting) {
              if (!waiting) return meter.resumed();
              check = true;
              speed = null;
              progress?.call(meter.held());
            },
          ) as Map;
        } on RpcException {
          // Shorter now than what is here of it.
          if (!check || have() == 0) rethrow;
          await startOver();
          continue;
        }
        final total = r['size'] as int;
        final changed = r['modTime'] as int?;
        if (check && have() > 0 && (total != size || changed != modTime)) {
          await startOver();
          continue;
        }
        check = false;
        final data = base64Decode(r['data'] as String? ?? '');
        if (maxBytes != null && (total > maxBytes || have() + data.length > maxBytes)) {
          throw FileTooLarge(total);
        }
        if (have() == 0) {
          inspectHead?.call(data, total);
          size = total;
          modTime = changed;
          await part?.begin(total, changed);
        }
        part == null ? out.add(data) : await part.add(data);
        final at = meter.at(have(), total, last: total == 0);
        speed = at.speed;
        progress?.call(at);
        if (data.isEmpty || have() >= total) {
          return part == null ? Downloaded.bytes(out.takeBytes()) : Downloaded.file(await part.finish(), have());
        }
      }
    } on RpcException {
      // No such file any more, or not one to read: nothing to go on with.
      keep = false;
      rethrow;
    } finally {
      await part?.close(discard: !keep);
    }
  }

  /// Sends [src] in pieces through [put], which takes each to the server.
  /// A piece whose connection went is sent again once that is back.
  Future<void> sendFile(
    UploadSource src,
    Future<void> Function(Uint8List piece, int offset, bool last) put, {
    void Function(TransferProgress at)? progress,
    bool Function()? stop,
  }) async {
    final meter = TransferMeter();
    for (var again = false; ; again = true) {
      var resent = false;
      try {
        await sendPieces(
          src,
          (piece, offset, last) {
            resent = false;
            return held(
              () => put(piece, offset, last),
              onWait: (waiting) {
                if (!waiting) return meter.resumed();
                resent = true;
                progress?.call(meter.held());
              },
              stop: stop,
            );
          },
          progress,
          meter,
        );
        return;
      } on RpcException {
        // The piece had arrived the first time, and a server from before
        // it took one twice says to start again: once, from the start.
        if (!resent || again) rethrow;
      }
    }
  }

  /// Uploads [src] to [path] on the server, in pieces. Fails with a
  /// `conflict` RpcException if the file exists and [overwrite] is false.
  Future<void> writeFile(
    String path,
    UploadSource src, {
    bool overwrite = false,
    String? expectedSha256,
    String? uploadId,
    void Function(TransferProgress at)? progress,
  }) => sendFile(
    src,
    (piece, offset, last) => call('fs.write', {
      'path': path,
      'data': base64Encode(piece),
      'offset': offset,
      'done': last,
      'overwrite': overwrite,
      'expectedSha256': ?expectedSha256,
      'uploadId': ?uploadId,
    }, const Duration(minutes: 2)),
    progress: progress,
  );

  Future<List<HistoryEntry>> history(String projectId) async => [
    for (final h in await call('project.history', {'id': projectId}) as List)
      HistoryEntry.fromJson(h as Map<String, dynamic>),
  ];

  Future<List<DeviceInfo>> devices() async => [
    for (final d in await call('device.list') as List) DeviceInfo.fromJson(d as Map<String, dynamic>),
  ];

  Future<void> revokeDevice(String id) => call('device.revoke', {'id': id});

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _stopUsagePolling();
    _sub?.cancel();
    _closeLanes();
    _conn?.close();
    ports.dispose();
    for (final c in _controllers.values) {
      c.dispose();
    }
    _alerts.close();
    _sessionAlerts.close();
    _resolved.close();
    super.dispose();
  }
}

// A live link to one server: keeps reconnecting, mirrors its projects and
// sessions, and routes pushes to open sessions.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../core/connection.dart';
import '../core/models.dart';
import '../core/noise.dart';
import '../core/transfer.dart';
import '../data/storage.dart';
import '../platform/push.dart';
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

  /// The coding agents the server knows, Claude Code first.
  List<CodingAgent> agents = [];

  List<CodingAgent> get installedAgents => [
    for (final a in agents)
      if (a.installed) a,
  ];

  CodingAgent? agentById(String? id) => agents.where((a) => a.id == (id ?? 'claude')).firstOrNull;

  /// Picks the agent of session [id], before it has started.
  Future<void> setAgent(String id, String agent) async {
    final s = SessionInfo.fromJson(await call('session.setAgent', {'id': id, 'agent': agent}) as Map<String, dynamic>);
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

  /// Reconnects at once, e.g. when the app returns to the foreground.
  void wake() {
    if (status != LinkStatus.connected && !_connecting && status != LinkStatus.rejected) {
      _retry?.cancel();
      _attempt = 0;
      _connect();
    }
  }

  Future<void> _connect() async {
    if (_disposed || _connecting) return;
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
      _onConnected(c);
    } on HandshakeRejected catch (e) {
      status = LinkStatus.rejected;
      error = e.reason;
      notifyListeners();
    } catch (e) {
      // The quick tunnel may have moved; ask the rendezvous where to.
      final moved = await _lookupMoved();
      if (moved != null) {
        try {
          final c = await _dial(moved);
          profile.url = moved;
          await onProfileChanged();
          _onConnected(c);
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

  Future<RclConnection> _dial(String url) => RclConnection.connect(
    baseUrl: url,
    key: identity,
    serverKey: profile.serverKey,
    deviceName: deviceName,
    pairCode: profile.paired ? null : pairCode,
    app: 'remote-cl/${Platform.operatingSystem}',
  );

  Future<String?> _lookupMoved() async {
    final base = profile.rendezvous;
    if (profile.local || base == null || base.isEmpty || profile.serverId.isEmpty) return null;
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
    final secs = focused ? 2 : min(30, pow(2, min(_attempt, 5)).toInt());
    _retry = Timer(Duration(seconds: secs), _connect);
  }

  Future<void> _onConnected(RclConnection c) async {
    _conn = c;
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
      if (info!.hostname.isNotEmpty && profile.name != info!.hostname) {
        profile.name = info!.hostname;
        await onProfileChanged();
      }
      await refresh();
      status = LinkStatus.connected;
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

  /// Where clones and new projects go on the server (made if missing);
  /// empty goes back to its config's folder.
  Future<void> setProjectsDir(String path) async {
    info = ServerInfo.fromJson(await call('server.setProjectsDir', {'path': path}) as Map<String, dynamic>);
    notifyListeners();
  }

  /// Names the server for every device; an empty name means its hostname.
  Future<void> renameServer(String name) => call('server.rename', {'name': name});

  Future<void> refresh() async {
    final ps = await call('project.list') as List;
    projects = [for (final p in ps) Project.fromJson(p as Map<String, dynamic>)];
    final ss = await call('session.list', {'archived': true}) as List;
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
    try {
      jobs = [for (final j in await call('job.list') as List) BackgroundJob.fromJson(j as Map<String, dynamic>)];
    } on RpcException {
      jobs = []; // an sailboat from before background sessions
    }
    try {
      final u = await call('usage.get');
      usage = [
        if (u is List)
          for (final x in u) AgentUsage.fromJson(x as Map<String, dynamic>),
      ];
    } on RpcException {
      usage = [];
    }
    try {
      final a = await call('agent.list');
      agents = [
        if (a is List)
          for (final x in a) CodingAgent.fromJson(x as Map<String, dynamic>),
      ];
    } on RpcException {
      agents = []; // an sailboat from before other agents
    }
    try {
      _setShells([for (final s in await call('shell.list') as List) ShellInfo.fromJson(s as Map<String, dynamic>)]);
    } on RpcException {
      _setShells([]); // an sailboat from before shells
    }
    notifyListeners();
  }

  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) {
    final c = _conn;
    if (c == null) return Future.error(const SocketException('Not connected'));
    return c.call(method, params, timeout);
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
        final t = TerminalData.fromJson(d as Map<String, dynamic>);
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
      case 'devices.changed':
        deviceListRevision++;
        notifyListeners();
      case 'server.info':
        info = ServerInfo.fromJson(d as Map<String, dynamic>);
        final u = info!.publicUrl;
        var changed = false;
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
    final r = await call('session.create', {
      if (agent != null && agent != 'claude') 'agent': agent,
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

  Future<FsListing> listDir(String path, {bool hidden = false}) async =>
      FsListing.fromJson(await call('fs.list', {'path': path, 'showHidden': hidden}) as Map<String, dynamic>);

  /// Downloads a server file in pieces; [progress] gets the fraction done.
  Future<Uint8List> readFile(String path, {void Function(double done)? progress, int? maxBytes}) async {
    final out = BytesBuilder(copy: false);
    for (;;) {
      final r = await call('fs.read', {'path': path, 'offset': out.length}, const Duration(minutes: 2)) as Map;
      final size = r['size'] as int;
      final data = base64Decode(r['data'] as String? ?? '');
      if (maxBytes != null && (size > maxBytes || out.length + data.length > maxBytes)) {
        throw StateError('파일이 너무 커서 열 수 없습니다');
      }
      out.add(data);
      progress?.call(size == 0 ? 1 : out.length / size);
      if (data.isEmpty || out.length >= size) return out.takeBytes();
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
    void Function(double done)? progress,
  }) => sendPieces(
    src,
    (piece, offset, last) => call('fs.write', {
      'path': path,
      'data': base64Encode(piece),
      'offset': offset,
      'done': last,
      'overwrite': overwrite,
      if (expectedSha256 != null) 'expectedSha256': expectedSha256,
      if (uploadId != null) 'uploadId': uploadId,
    }, const Duration(minutes: 2)),
    progress,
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
    _sub?.cancel();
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

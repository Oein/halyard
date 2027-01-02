// Mirrors server/internal/proto/proto.go. Keep the two in step.
import 'dart:convert';
import 'dart:typed_data';

import 'accounts.dart';

DateTime? _time(Object? v) {
  if (v is! String || v.isEmpty || v.startsWith('0001-')) return null;
  return DateTime.tryParse(v)?.toLocal();
}

/// Mute deadlines use Unix milliseconds, with -1 for an indefinite mute.
bool muteActive(int until, [DateTime? now]) =>
    until == -1 || until > (now ?? DateTime.now()).millisecondsSinceEpoch;

class Project {
  Project({
    required this.id,
    required this.name,
    required this.path,
    this.createdAt,
    this.running = 0,
    this.git = false,
    this.alwaysWorktree = false,
    this.muteUntil = 0,
  });
  final String id;
  final String name;
  final String path;
  final DateTime? createdAt;
  final int running;
  final bool git;
  final bool alwaysWorktree;
  final int muteUntil;
  bool get doNotDisturb => muteActive(muteUntil);

  factory Project.fromJson(Map<String, dynamic> j) => Project(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    path: j['path'] as String? ?? '',
    createdAt: _time(j['createdAt']),
    running: j['running'] as int? ?? 0,
    git: j['git'] as bool? ?? false,
    alwaysWorktree: j['alwaysWorktree'] as bool? ?? false,
    muteUntil: (j['muteUntil'] as num?)?.toInt() ?? (j['doNotDisturb'] == true ? -1 : 0),
  );
}

abstract final class SessionState {
  static const starting = 'starting';
  static const idle = 'idle';
  static const working = 'working';
  static const waiting = 'waiting';
  static const exited = 'exited';

  /// Created but not started: Claude Code starts with the first message.
  static const fresh = 'new';
}

class SessionInfo {
  SessionInfo({
    required this.id,
    this.projectId,
    required this.scratch,
    required this.cwd,
    required this.title,
    required this.state,
    this.permissionMode,
    this.model,
    this.createdAt,
    this.lastActiveAt,
    this.archived = false,
    this.transcriptId = '',
    this.lastSeq = 0,
    this.status,
    this.pending = const [],
    this.exitError,
    this.worktree,
    this.branch,
    this.wantWorktree = false,
    this.agents = const [],
    this.tasks = const [],
    this.workflows = const [],
    this.artifacts = const [],
    this.ports = const [],
    this.agent,
    this.effort,
    this.ultracode = false,
    this.muteUntil = 0,
    this.fastAvailable = false,
    this.fastMode = false,
    this.chatView,
    this.idleStopped = false,
    this.docker = false,
    this.preparing,
    this.shell,
    this.shellOutput,
    this.interrupts = const {},
    this.streaming,
    this.streamingCut = false,
    this.codexQueue = const [],
    this.codexHeld = const [],
    this.suggestion,
    this.models = const [],
    this.efforts,
    this.account,
  });

  /// The Claude account it runs on ([ClaudeAccount.id]); null: the
  /// server's own.
  final String? account;

  final String id;
  final String? projectId;
  final bool scratch;
  final String cwd;
  final String title;
  final String state;
  final String? permissionMode;
  final String? model;
  final DateTime? createdAt;
  final DateTime? lastActiveAt;
  final bool archived;
  final String transcriptId;
  final int lastSeq;
  final Map<String, dynamic>? status;
  final List<PermissionRequest> pending;
  final String? exitError;
  final String? worktree;
  final String? branch;

  /// A fresh session will get a worktree when it starts.
  final bool wantWorktree;

  /// Subagents Claude started, oldest first (running sessions only).
  final List<AgentInfo> agents;
  int get runningAgents => agents.where((a) => a.running).length;

  /// Claude between turns while its agents or workflows still run.
  bool get agentsOnly => state == SessionState.idle && (runningAgents > 0 || runningWorkflows > 0);

  /// Background shells and monitors Claude started, oldest first (running
  /// sessions only).
  final List<TaskInfo> tasks;

  /// Ports Claude showed the user (sailboat's share_port tool), to open here.
  final List<SharedPort> ports;

  /// The coding agent the session runs (a [CodingAgent] id); null for
  /// Claude Code. Others show as their terminal.
  final String? agent;

  /// The effort level asked for (low … max); null: the default.
  final String? effort;

  /// Claude Code's ultracode is on in the running session.
  final bool ultracode;
  final bool fastAvailable, fastMode;
  final int muteUntil;

  /// What the server says of [chat]; null from servers before other agents.
  final bool? chatView;

  /// Stopped for sitting idle: a message starts it again.
  final bool idleStopped;

  /// Runs in a container of its own (the server's Docker mode).
  final bool docker;

  /// What a Docker session's terminal is doing before the agent is up:
  /// "build" (its image) or "start" (its container); null once it runs.
  final String? preparing;

  /// Whether its conversation shows as a chat (Claude Code's, Codex's,
  /// agy's); otherwise only its terminal.
  bool get chat => chatView ?? claude;
  bool get claude => agent == null || agent == 'claude';
  int get runningTasks => tasks.where((t) => t.running).length;

  /// Claude Code's workflow runs in this session.
  final List<WorkflowRun> workflows;

  /// Pages Claude published on claude.ai in this session, newest first.
  final List<ArtifactInfo> artifacts;
  int get runningWorkflows => workflows.where((w) => w.running).length;

  /// A "!" command the user ran that has not finished (Claude Code records
  /// it only once it ends).
  final String? shell;

  /// What [shell] has printed so far (its last 8KB).
  final String? shellOutput;

  /// The reply Claude is writing, read off its terminal before the
  /// transcript has it: drawn text, without its markdown.
  final String? streaming;

  /// Only the end of [streaming]: its start scrolled off the terminal.
  final bool streamingCut;

  final List<String> codexQueue, codexHeld;

  /// The next prompt Claude Code suggests while Claude is idle (Tab takes
  /// it in Claude Code, and in the app).
  final String? suggestion;

  /// Seqs of events after which a turn was cut short by Esc before any
  /// reply: the transcript has no trace of those.
  final Set<int> interrupts;

  /// The models the session's agent can switch to (Codex's), for
  /// session.setModel; empty when it lists none.
  final List<ModelChoice> models;

  /// The effort levels its model takes, 'auto' first; null: the app's own.
  final List<String>? efforts;

  bool get bypass => permissionMode == 'bypassPermissions';

  /// Claude Code is running in this session.
  bool get running => state != SessionState.exited && state != SessionState.fresh;

  /// Waiting for its first message to start.
  bool get fresh => state == SessionState.fresh;

  factory SessionInfo.fromJson(Map<String, dynamic> j) => SessionInfo(
    id: j['id'] as String,
    projectId: (j['projectId'] as String?)?.isEmpty ?? true ? null : j['projectId'] as String,
    scratch: j['scratch'] as bool? ?? false,
    account: (j['account'] as String?)?.isEmpty ?? true ? null : j['account'] as String,
    cwd: j['cwd'] as String? ?? '',
    title: j['title'] as String? ?? '',
    state: j['state'] as String? ?? SessionState.exited,
    permissionMode: j['permissionMode'] as String?,
    model: j['model'] as String?,
    createdAt: _time(j['createdAt']),
    lastActiveAt: _time(j['lastActiveAt']),
    archived: j['archived'] as bool? ?? false,
    transcriptId: j['transcriptId'] as String? ?? '',
    lastSeq: j['lastSeq'] as int? ?? 0,
    status: j['status'] as Map<String, dynamic>?,
    pending: [
      for (final p in (j['pending'] as List? ?? const [])) PermissionRequest.fromJson(p as Map<String, dynamic>),
    ],
    exitError: j['exitError'] as String?,
    worktree: j['worktree'] as String?,
    branch: j['branch'] as String?,
    wantWorktree: j['wantWorktree'] as bool? ?? false,
    agents: [for (final a in (j['agents'] as List? ?? const [])) AgentInfo.fromJson(a as Map<String, dynamic>)],
    tasks: [for (final t in (j['tasks'] as List? ?? const [])) TaskInfo.fromJson(t as Map<String, dynamic>)],
    workflows: [for (final w in (j['workflows'] as List? ?? const [])) WorkflowRun.fromJson(w as Map<String, dynamic>)],
    artifacts: [
      for (final a in (j['artifacts'] as List? ?? const [])) ArtifactInfo.fromJson(a as Map<String, dynamic>),
    ],
    ports: [for (final p in (j['ports'] as List? ?? const [])) SharedPort.fromJson(p as Map<String, dynamic>)],
    chatView: j['chat'] as bool?,
    idleStopped: j['idleStopped'] as bool? ?? false,
    docker: j['docker'] as bool? ?? false,
    preparing: (j['preparing'] as String?)?.isEmpty ?? true ? null : j['preparing'] as String,
    effort: switch (j['effort']) {
      final String e when e.isNotEmpty => e,
      _ => null,
    },
    ultracode: j['ultracode'] as bool? ?? false,
    muteUntil: (j['muteUntil'] as num?)?.toInt() ?? 0,
    fastAvailable: j['fastAvailable'] as bool? ?? false,
    fastMode: j['fastMode'] as bool? ?? false,
    agent: switch (j['agent']) {
      final String a when a.isNotEmpty => a,
      _ => null,
    },
    shell: (j['shell'] as Map?)?['command'] as String?,
    shellOutput: (j['shell'] as Map?)?['output'] as String?,
    interrupts: {for (final n in (j['interrupts'] as List? ?? const [])) n as int},
    streaming: j['streaming'] as String?,
    streamingCut: j['streamingCut'] as bool? ?? false,
    codexQueue: [for (final item in j['codexQueue'] as List? ?? const []) if (item is String) item],
    codexHeld: [for (final item in j['held'] as List? ?? const []) if (item is String) item],
    suggestion: (j['suggestion'] as String?)?.isEmpty ?? true ? null : j['suggestion'] as String,
    models: [for (final m in (j['models'] as List? ?? const [])) ModelChoice.fromJson(m as Map<String, dynamic>)],
    efforts: switch (j['efforts']) {
      final List l when l.isNotEmpty => [for (final e in l) e as String],
      _ => null,
    },
  );

  /// Model name from the statusline, e.g. "Opus 5.5".
  String? get modelName => (status?['model'] as Map?)?['display_name'] as String?;

  /// Context window use in percent, from the statusline.
  double? get contextPercent => ((status?['context_window'] as Map?)?['used_percentage'] as num?)?.toDouble();

  /// Context window size in tokens, from the statusline.
  int? get contextSize => ((status?['context_window'] as Map?)?['context_window_size'] as num?)?.toInt();

  /// Tokens in the context window now, when the status tells them exactly
  /// (Codex's); Claude Code's leaves them to be worked out from the percent.
  int? get contextTokens => ((status?['context_window'] as Map?)?['current_tokens'] as num?)?.toInt();

  /// Lines added and removed in this session, from the statusline.
  int get linesAdded => ((status?['cost'] as Map?)?['total_lines_added'] as num?)?.toInt() ?? 0;
  int get linesRemoved => ((status?['cost'] as Map?)?['total_lines_removed'] as num?)?.toInt() ?? 0;
}

/// A model an agent can switch to, with the effort levels it takes.
class ModelChoice {
  const ModelChoice({
    required this.id,
    required this.name,
    this.description = '',
    this.efforts = const [],
    this.defaultEffort,
    this.resolvedModel,
    this.overflow = false,
  });

  final String id;
  final String name;
  final String description;
  final List<String> efforts;
  final String? defaultEffort;

  /// The full model id an alias [id] stands for, and whether it is an older
  /// model (both from newer servers).
  final String? resolvedModel;
  final bool overflow;

  factory ModelChoice.fromJson(Map<String, dynamic> j) => ModelChoice(
    id: j['id'] as String,
    name: switch (j['name']) {
      final String n when n.isNotEmpty => n,
      _ => j['id'] as String,
    },
    description: j['description'] as String? ?? '',
    efforts: [for (final e in (j['efforts'] as List? ?? const [])) e as String],
    defaultEffort: j['defaultEffort'] as String?,
    resolvedModel: j['resolvedModel'] as String?,
    overflow: j['overflow'] as bool? ?? false,
  );
}

abstract final class EventKind {
  static const user = 'user';
  static const assistantText = 'assistant_text';
  static const thinking = 'thinking';
  static const toolUse = 'tool_use';
  static const toolResult = 'tool_result';
  static const title = 'title';
  static const interrupted = 'interrupted';
  static const command = 'command';
  static const commandOutput = 'command_output';
  static const compact = 'compact';
  static const queued = 'queued';
  static const unqueued = 'unqueued';
  static const summary = 'summary';
  static const shell = 'shell';
  static const shellOutput = 'shell_output';
  static const task = 'task';
  static const goal = 'goal';
}

/// The session's /goal: after each turn Claude Code checks the condition
/// and keeps Claude working until it is met.
class Goal {
  Goal(this.condition, this.setAt);
  final String condition;
  final DateTime? setAt;

  /// set, checked (not met yet), met, failed (judged impossible), paused
  /// (Codex: paused, out of budget or usage; it may resume), cleared.
  String status = 'set';

  /// Why the last check said it is (not) met.
  String? reason;
  int checks = 0;
  DateTime? endedAt;

  bool get active => status == 'set' || status == 'checked';

  /// The newest goal, active or not; null when none was ever set.
  static Goal? latest(Iterable<TimelineEvent> events) {
    Goal? g;
    for (final e in events) {
      if (e.kind != EventKind.goal) continue;
      final status = e.input?['status'] as String? ?? 'checked';
      if (status == 'set' && g != null && g.condition == e.text && g.status == 'paused') {
        // A paused (Codex) goal resumed: the same goal goes on.
        g.reason = null;
        g.endedAt = null;
      } else if (status == 'set' || g == null || g.condition != e.text) {
        g = Goal(e.text, e.time);
      }
      g.status = status;
      if (status == 'checked') g.checks++;
      final reason = e.input?['reason'] as String?;
      if (reason != null && reason.isNotEmpty) g.reason = reason;
      if (!g.active) g.endedAt = e.time;
    }
    return g;
  }
}

/// A /btw side question: answered off to the side, outside the
/// conversation Claude remembers.
class Btw {
  Btw({required this.id, required this.question, this.answer = '', required this.state, this.time});
  final String id;
  final String question;
  final String answer;
  final String state; // asking, done, failed
  final DateTime? time;

  bool get asking => state == 'asking';
  bool get failed => state == 'failed';

  factory Btw.fromJson(Map<String, dynamic> j) => Btw(
    id: j['id'] as String,
    question: j['question'] as String? ?? '',
    answer: j['answer'] as String? ?? '',
    state: j['state'] as String? ?? 'asking',
    time: _time(j['time']),
  );
}

class TimelineEvent {
  TimelineEvent({
    required this.seq,
    required this.kind,
    this.time,
    this.msgId,
    this.text = '',
    this.toolUseId,
    this.toolName,
    this.input,
    this.isError = false,
    this.truncated = false,
    this.sidechain = false,
    this.images = 0,
    this.uuid,
  });

  final int seq;
  final String kind;
  final DateTime? time;
  final String? msgId;
  final String text;
  final String? toolUseId;
  final String? toolName;
  final Map<String, dynamic>? input;
  final bool isError;
  final bool truncated;
  final bool sidechain;
  final int images;

  /// The transcript entry it came from: a prompt's is what rewinding to it
  /// names.
  final String? uuid;

  factory TimelineEvent.fromJson(Map<String, dynamic> j) {
    final input = j['input'];
    return TimelineEvent(
      seq: j['seq'] as int,
      kind: j['kind'] as String,
      time: _time(j['time']),
      msgId: j['msgId'] as String?,
      text: j['text'] as String? ?? '',
      toolUseId: j['toolUseId'] as String?,
      toolName: j['toolName'] as String?,
      input: input is Map<String, dynamic> ? input : null,
      isError: j['isError'] as bool? ?? false,
      truncated: j['truncated'] as bool? ?? false,
      sidechain: j['sidechain'] as bool? ?? false,
      images: j['images'] as int? ?? 0,
      uuid: j['uuid'] as String?,
    );
  }
}

class PermissionRequest {
  PermissionRequest({
    required this.sessionId,
    required this.requestId,
    required this.kind,
    this.toolName,
    this.toolUseId,
    this.input,
    this.suggestions = const [],
    this.createdAt,
  });

  final String sessionId;
  final String requestId;

  /// "tool", "question" (AskUserQuestion) or "trust".
  final String kind;
  final String? toolName;
  final String? toolUseId;
  final Map<String, dynamic>? input;
  final List<Map<String, dynamic>> suggestions;
  final DateTime? createdAt;

  factory PermissionRequest.fromJson(Map<String, dynamic> j) => PermissionRequest(
    sessionId: j['sessionId'] as String,
    requestId: j['requestId'] as String,
    kind: j['kind'] as String? ?? 'tool',
    toolName: j['toolName'] as String?,
    toolUseId: j['toolUseId'] as String?,
    input: j['input'] is Map<String, dynamic> ? j['input'] as Map<String, dynamic> : null,
    suggestions: [
      for (final s in (j['suggestions'] as List? ?? const []))
        if (s is Map<String, dynamic>) s,
    ],
    createdAt: _time(j['createdAt']),
  );

  List<Question> get questions => [
    for (final q in (input?['questions'] as List? ?? const []))
      if (q is Map<String, dynamic>) Question.fromJson(q),
  ];
}

class Question {
  Question({required this.question, required this.header, required this.options, required this.multiSelect});
  final String question;
  final String header;
  final List<QuestionOption> options;
  final bool multiSelect;

  factory Question.fromJson(Map<String, dynamic> j) => Question(
    question: j['question'] as String? ?? '',
    header: j['header'] as String? ?? '',
    multiSelect: j['multiSelect'] as bool? ?? false,
    options: [
      for (final o in (j['options'] as List? ?? const []))
        if (o is Map<String, dynamic>)
          QuestionOption(label: o['label'] as String? ?? '', description: o['description'] as String? ?? ''),
    ],
  );
}

class QuestionOption {
  QuestionOption({required this.label, required this.description});
  final String label;
  final String description;
}

/// One of Claude Code's background sessions (`claude agents`), run by its
/// own daemon on the server. Its terminal is `job:<id>`.
class BackgroundJob {
  BackgroundJob({
    required this.id,
    this.name = '',
    this.intent = '',
    this.state = '',
    this.detail = '',
    this.tempo = '',
    this.needsYou = false,
    this.needs = '',
    this.result = '',
    this.cwd = '',
    this.cwdProblem = '',
    this.updatedAt,
  });
  final String id;
  final String name, intent, state, detail, tempo, needs, result, cwd;

  /// Why the server cannot reach [cwd]: "missing", "denied" or "".
  final String cwdProblem;

  /// [cwdProblem] in words, or null when the folder is fine.
  String? get problem => switch (cwdProblem) {
    'missing' => '폴더가 없습니다',
    'denied' => '폴더에 접근할 수 없습니다',
    _ => null,
  };
  final bool needsYou;
  final DateTime? updatedAt;

  String get title => name.isNotEmpty ? name : (intent.isNotEmpty ? intent : id);
  bool get done => state == 'done' || state == 'failed' || state == 'stopped';
  bool get active => !done && !needsYou && tempo != 'idle';

  /// The terminal id for terminal.* calls.
  String get terminalId => 'job:$id';

  factory BackgroundJob.fromJson(Map<String, dynamic> j) => BackgroundJob(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    intent: j['intent'] as String? ?? '',
    state: j['state'] as String? ?? '',
    detail: j['detail'] as String? ?? '',
    tempo: j['tempo'] as String? ?? '',
    needsYou: j['needsYou'] as bool? ?? false,
    needs: j['needs'] as String? ?? '',
    result: j['result'] as String? ?? '',
    cwd: j['cwd'] as String? ?? '',
    cwdProblem: j['cwdProblem'] as String? ?? '',
    updatedAt: _time(j['updatedAt']),
  );
}

enum FileEditor { preview, vscode, cursor }

class ServerInfo {
  ServerInfo({
    required this.version,
    required this.protocolVersion,
    required this.hostname,
    this.publicUrl,
    this.direct,
    this.claudeVersion,
    required this.deviceId,
    required this.home,
    required this.projectsDir,
    required this.pushEnabled,
    this.terminalInputSize = false,
    this.checkedFileWrites = false,
    this.idleStopMinutes = 0,
    this.muteUntil = 0,
    this.sailfiles = false,
    this.dockerMode = false,
    this.dockerProblem,
    this.containerRetentionMinutes = 0,
    this.shares = false,
    this.guest,
    this.accounts = false,
    this.accountsProblem,
    this.accountBadges = false,
    this.accountBadgeColors = false,
    this.accountsDisable = false,
    this.usageHistory = false,
    this.claudeUsageAuto,
    this.previewLimitMB,
  });

  /// The preview limit where the server does not tell one (an older server).
  static const defaultPreviewLimit = 32 << 20;

  /// The largest file the app opens in its preview, in MiB (the server's
  /// previewLimitMB); 0: no limit, null: not told.
  final int? previewLimitMB;

  /// [previewLimitMB] in bytes; null: no limit.
  int? get previewLimit => switch (previewLimitMB) {
    null => defaultPreviewLimit,
    0 => null,
    final mb => mb << 20,
  };

  /// The server keeps several Claude accounts (an older one, and a guest's
  /// connection, do not say so).
  final bool accounts;

  /// usage.history is there (the owner's connection to a newer server).
  final bool usageHistory;

  /// The server asks Claude Code for its accounts' usage on its own; false:
  /// only when refreshed by hand. Null for a guest, and from an older
  /// server, which cannot turn it off.
  final bool? claudeUsageAuto;

  /// Why no account can be added there; null when one can.
  final String? accountsProblem;

  /// Accounts can be given a badge (account.setBadge).
  final bool accountBadges;

  /// account.setBadge takes a color.
  final bool accountBadgeColors;

  /// Accounts can be turned off there (an older server cannot).
  final bool accountsDisable;

  /// The server can share a session or a project with other people.
  final bool shares;

  /// What this connection was given, when it came in through a share;
  /// null for the owner's devices.
  final List<GuestGrant>? guest;

  /// A stopped Docker session's container is removed after this long; 0:
  /// kept with the session.
  final int containerRetentionMinutes;

  /// The server knows Docker mode (an older one does not).
  final bool sailfiles;

  /// New sessions run in containers built from their projects' Sailfiles.
  final bool dockerMode;

  /// Why the server cannot run Docker mode; null when it can.
  final String? dockerProblem;

  /// Sessions idle this long have their Claude stopped; 0: never.
  final int idleStopMinutes;
  final int muteUntil;

  final String version;
  final int protocolVersion;
  final String hostname;
  final String? publicUrl;

  /// The server's addresses on its own network ("host:port"); empty when it
  /// has none, null when it does not say (an older server, a guest).
  final List<String>? direct;
  final String? claudeVersion;
  final String deviceId;
  final String home;
  final String projectsDir;
  final bool pushEnabled;
  final bool terminalInputSize;
  final bool checkedFileWrites;

  factory ServerInfo.fromJson(Map<String, dynamic> j) => ServerInfo(
    shares: j['shares'] as bool? ?? false,
    accounts: j['accounts'] as bool? ?? false,
    accountBadges: j['accountBadges'] as bool? ?? false,
    accountBadgeColors: j['accountBadgeColors'] as bool? ?? false,
    usageHistory: j['usageHistory'] as bool? ?? false,
    claudeUsageAuto: j['claudeUsageAuto'] as bool?,
    accountsProblem: (j['accountsProblem'] as String?)?.isEmpty ?? true ? null : j['accountsProblem'] as String,
    accountsDisable: j['accountsDisable'] as bool? ?? false,
    guest: j['guest'] is Map
        ? [for (final g in (j['guest'] as Map)['grants'] as List? ?? const []) GuestGrant.fromJson(g as Map<String, dynamic>)]
        : null,
    muteUntil: (j['muteUntil'] as num?)?.toInt() ?? 0,
    idleStopMinutes: (j['idleStopMinutes'] as num?)?.toInt() ?? 0,
    sailfiles: j['sailfiles'] as bool? ?? false,
    dockerMode: j['dockerMode'] as bool? ?? false,
    containerRetentionMinutes: (j['containerRetentionMinutes'] as num?)?.toInt() ?? 0,
    dockerProblem: (j['dockerProblem'] as String?)?.isEmpty ?? true ? null : j['dockerProblem'] as String,
    version: j['version'] as String? ?? '',
    protocolVersion: j['protocolVersion'] as int? ?? 0,
    hostname: j['hostname'] as String? ?? '',
    publicUrl: j['publicUrl'] as String?,
    direct: j['direct'] is List ? [for (final a in j['direct'] as List) a as String] : null,
    claudeVersion: j['claudeVersion'] as String?,
    deviceId: j['deviceId'] as String? ?? '',
    home: j['home'] as String? ?? '',
    projectsDir: j['projectsDir'] as String? ?? '',
    pushEnabled: j['pushEnabled'] as bool? ?? false,
    terminalInputSize: j['terminalInputSize'] as bool? ?? false,
    checkedFileWrites: j['checkedFileWrites'] as bool? ?? false,
    previewLimitMB: (j['previewLimitMB'] as num?)?.toInt(),
  );
}

class FsEntry {
  FsEntry({required this.name, required this.dir, this.git = false, this.size = 0});
  final String name;
  final bool dir;
  final bool git;
  final int size;
}

class FsListing {
  FsListing({required this.path, this.parent, required this.entries});
  final String path;
  final String? parent;
  final List<FsEntry> entries;

  factory FsListing.fromJson(Map<String, dynamic> j) => FsListing(
    path: j['path'] as String,
    parent: j['parent'] as String?,
    entries: [
      for (final e in (j['entries'] as List? ?? const []))
        FsEntry(
          name: e['name'] as String,
          dir: e['dir'] as bool? ?? false,
          git: e['git'] as bool? ?? false,
          size: e['size'] as int? ?? 0,
        ),
    ],
  );
}

class HistoryEntry {
  HistoryEntry({
    required this.claudeSessionId,
    required this.title,
    this.firstPrompt,
    this.modifiedAt,
    required this.known,
    this.archived = false,
    this.agent,
    this.path,
  });

  /// Claude Code's session id, or the thread id of [agent]'s ("codex").
  final String claudeSessionId;

  /// The agent that ran it; null for Claude Code.
  final String? agent;

  /// Its transcript on the server.
  final String? path;
  final String title;
  final String? firstPrompt;
  final DateTime? modifiedAt;
  final bool known;

  /// The app's session for it is in the archive.
  final bool archived;

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
    claudeSessionId: j['claudeSessionId'] as String,
    title: j['title'] as String? ?? '',
    firstPrompt: j['firstPrompt'] as String?,
    modifiedAt: _time(j['modifiedAt']),
    known: j['known'] as bool? ?? false,
    archived: j['archived'] as bool? ?? false,
    agent: j['agent'] as String?,
    path: j['path'] as String?,
  );
}

class DeviceInfo {
  DeviceInfo({
    required this.id,
    required this.name,
    this.createdAt,
    this.lastSeen,
    required this.current,
    required this.push,
    this.connected,
    this.guest = false,
  });
  final String id;
  final String name;
  final DateTime? createdAt;
  final DateTime? lastSeen;
  final bool current;
  final bool push;
  final bool? connected;

  /// Joined through a share: reaches only what was shared.
  final bool guest;

  factory DeviceInfo.fromJson(Map<String, dynamic> j) => DeviceInfo(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    createdAt: _time(j['createdAt']),
    lastSeen: _time(j['lastSeen']),
    current: j['current'] as bool? ?? false,
    push: j['push'] as bool? ?? false,
    connected: j['connected'] as bool?,
    guest: j['guest'] as bool? ?? false,
  );
}

/// What a guest may do in a shared session or project.
enum ShareRole {
  /// Read the conversation.
  view,

  /// Also send messages and answer the agent's questions; approves nothing.
  chat,

  /// Also approve requests, run "!" commands and use the session's
  /// terminal: all the session offers.
  full;

  /// What an unknown role (a newer server's) falls back to: the least.
  static ShareRole parse(Object? s) => values.where((r) => r.name == s).firstOrNull ?? view;
}

/// One session or project shared with this (guest) connection.
class GuestGrant {
  GuestGrant({required this.project, required this.targetId, required this.role});

  /// A whole project; otherwise one session.
  final bool project;
  final String targetId;
  final ShareRole role;

  factory GuestGrant.fromJson(Map<String, dynamic> j) => GuestGrant(
    project: j['kind'] == 'project',
    targetId: j['targetId'] as String? ?? '',
    role: ShareRole.parse(j['role']),
  );
}

/// A session or project the owner shares: whoever has [webUrl] opens it in
/// a browser, and [appUri] in the app.
class ShareInfo {
  ShareInfo({
    required this.id,
    required this.project,
    required this.targetId,
    required this.title,
    required this.role,
    this.webUrl,
    this.appUri,
    this.devices = 0,
    this.online = 0,
  });
  final String id;
  final bool project;
  final String targetId;
  final String title;
  final ShareRole role;

  /// Null while the server has no public address.
  final String? webUrl, appUri;

  /// Apps that joined through it, and guests connected now.
  final int devices, online;

  static String? _link(Object? s) => s is String && s.isNotEmpty ? s : null;

  factory ShareInfo.fromJson(Map<String, dynamic> j) => ShareInfo(
    id: j['id'] as String,
    project: j['kind'] == 'project',
    targetId: j['targetId'] as String? ?? '',
    title: j['title'] as String? ?? '',
    role: ShareRole.parse(j['role']),
    webUrl: _link(j['webUrl']),
    appUri: _link(j['appUri']),
    devices: (j['devices'] as num?)?.toInt() ?? 0,
    online: (j['online'] as num?)?.toInt() ?? 0,
  );
}

/// Terminal output; Go encodes []byte as base64.
class TerminalData {
  TerminalData({required this.sessionId, required this.data, required this.reset, this.replay = false, this.generation, this.offset});
  final String sessionId;
  final Uint8List data;
  final bool reset;

  final bool replay;
  final String? generation;
  final int? offset;

  factory TerminalData.fromJson(Map<String, dynamic> j) => TerminalData(
    sessionId: j['sessionId'] as String,
    data: j['data'] == null ? Uint8List(0) : base64Decode(j['data'] as String),
    reset: j['reset'] as bool? ?? false,
    replay: j['replay'] as bool? ?? false,
    generation: j['generation'] as String?,
    offset: j['offset'] as int?,
  );
}

/// What a pairing QR code or link holds: rcl://pair?u=…&k=…&c=…
/// A subagent Claude started with the Agent tool.
class AgentInfo {
  AgentInfo({
    required this.id,
    this.type,
    this.description,
    this.toolUseId,
    this.background = false,
    this.running = false,
    this.status,
    this.startedAt,
    this.updatedAt,
    this.activity,
    this.tools = 0,
    this.phase,
    this.tokens = 0,
    this.unfinished = false,
    this.model,
  });

  /// The id of the model it runs on; null from a server that does not tell.
  final String? model;

  /// [model] as shown: "Opus 5.6".
  String? get modelName => model == null || model!.isEmpty ? null : modelIdName(model!);

  /// For an agent of a workflow run: its phase, and its context size.
  final String? phase;
  final int tokens;

  /// A workflow agent whose run ended before it returned.
  final bool unfinished;

  final String id;
  final String? type;
  final String? description;
  final String? toolUseId;
  final bool background;
  final bool running;

  /// How it ended: completed, failed, killed, stopped; null while it runs.
  final String? status;

  /// Stopped (by the user, TaskStop or a kill) rather than done.
  bool get stopped => !running && (status == 'killed' || status == 'stopped');

  /// Ended by an error.
  bool get failed => !running && status == 'failed';
  final DateTime? startedAt;
  final DateTime? updatedAt;

  /// What it did last: a tool call, or the start of its text.
  final String? activity;
  final int tools;

  factory AgentInfo.fromJson(Map<String, dynamic> j) => AgentInfo(
    id: j['id'] as String,
    type: j['type'] as String?,
    description: j['description'] as String?,
    toolUseId: j['toolUseId'] as String?,
    background: j['background'] as bool? ?? false,
    running: j['running'] as bool? ?? false,
    status: j['status'] as String?,
    startedAt: _time(j['startedAt']),
    updatedAt: _time(j['updatedAt']),
    activity: j['activity'] as String?,
    tools: j['tools'] as int? ?? 0,
    phase: j['phase'] as String?,
    tokens: (j['tokens'] as num?)?.toInt() ?? 0,
    unfinished: j['unfinished'] as bool? ?? false,
    model: j['model'] as String?,
  );
}

/// A model id as its agent names the model: "Opus 5.6" for claude-opus-5-6
/// (with or without a date or "[1m]"), "Sonnet" for the alias, "GPT-6.2-Sol"
/// for gpt-6.2-sol. Any other id stays as it is.
String modelIdName(String id) {
  String cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);
  final m = RegExp(r'claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?(?!\d)').firstMatch(id);
  if (m != null) return '${cap(m[1]!)} ${m[2]}${m[3] == null ? '' : '.${m[3]}'}';
  final alias = RegExp(r'^([a-z]+)(?:\[[^\]]*\])?$').firstMatch(id);
  if (alias != null) return cap(alias[1]!);
  if (id.startsWith('gpt-')) return ['GPT', ...id.split('-').skip(1).map(cap)].join('-');
  return id;
}

/// One of Claude Code's workflow runs: a script running many agents, as
/// its terminal shows it (done of total agents, the time since it started,
/// tokens).
class WorkflowRun {
  WorkflowRun({
    required this.id,
    required this.name,
    this.description,
    this.toolUseId,
    this.phases = const [],
    this.phase,
    this.done = 0,
    this.total = 0,
    this.running = false,
    this.status,
    this.startedAt,
    this.endedAt,
    this.tokens = 0,
    this.agents = const [],
  });
  final String id, name;
  final String? description, toolUseId, phase, status;
  final List<String> phases;
  final int done, total, tokens;
  final bool running;
  final DateTime? startedAt, endedAt;
  final List<AgentInfo> agents;

  bool get failed => status == 'failed' || status == 'killed';

  factory WorkflowRun.fromJson(Map<String, dynamic> j) => WorkflowRun(
    id: j['id'] as String,
    name: j['name'] as String? ?? j['id'] as String,
    description: j['description'] as String?,
    toolUseId: j['toolUseId'] as String?,
    phases: [for (final p in (j['phases'] as List? ?? const [])) p as String],
    phase: j['phase'] as String?,
    done: (j['done'] as num?)?.toInt() ?? 0,
    total: (j['total'] as num?)?.toInt() ?? 0,
    running: j['running'] as bool? ?? false,
    status: j['status'] as String?,
    startedAt: _time(j['startedAt']),
    endedAt: _time(j['endedAt']),
    tokens: (j['tokens'] as num?)?.toInt() ?? 0,
    agents: [for (final a in (j['agents'] as List? ?? const [])) AgentInfo.fromJson(a as Map<String, dynamic>)],
  );
}

/// A command Claude runs in the background: a Bash call with
/// run_in_background, or a Monitor, whose output lines come in as events.
class TaskInfo {
  TaskInfo({
    required this.id,
    required this.kind,
    this.command,
    this.description,
    this.running = false,
    this.status,
    this.summary,
    this.startedAt,
    this.endedAt,
    this.events = 0,
    this.lastEvent,
  });

  final String id;

  /// shell or monitor.
  final String kind;
  final String? command;
  final String? description;
  final bool running;

  /// completed, failed, killed, stopped; null while running.
  final String? status;
  final String? summary;
  final DateTime? startedAt;
  final DateTime? endedAt;
  final int events;
  final String? lastEvent;

  bool get monitor => kind == 'monitor';
  bool get failed => status == 'failed' || status == 'killed';

  factory TaskInfo.fromJson(Map<String, dynamic> j) => TaskInfo(
    id: j['id'] as String,
    kind: j['kind'] as String? ?? 'shell',
    command: j['command'] as String?,
    description: j['description'] as String?,
    running: j['running'] as bool? ?? false,
    status: j['status'] as String?,
    summary: j['summary'] as String?,
    startedAt: _time(j['startedAt']),
    endedAt: _time(j['endedAt']),
    events: j['events'] as int? ?? 0,
    lastEvent: j['lastEvent'] as String?,
  );
}

class PairLink {
  PairLink({
    required this.url,
    required this.serverKey,
    required this.code,
    this.name,
    required this.serverId,
    this.rendezvous,
    this.direct = const [],
  });
  final String url;

  /// The server's addresses on its own network, when the link has them
  /// (`l`, comma separated); an older app ignores them.
  final List<String> direct;
  final Uint8List serverKey;
  final String code;
  final String? name;
  final String serverId;
  final String? rendezvous;

  /// The link in the address of a shared page, `<server>/share#k=…&c=…`:
  /// the server is the one the page came from. Null when [page] has none.
  static PairLink? fromSharePage(Uri page) {
    final q = Uri.splitQueryString(page.fragment);
    if (!q.containsKey('k') || !q.containsKey('c')) return null;
    try {
      return parse(Uri(scheme: 'rcl', host: 'pair', queryParameters: {...q, 'u': page.origin}).toString());
    } on FormatException {
      return null;
    }
  }

  static PairLink parse(String s) {
    final uri = Uri.tryParse(s.trim());
    if (uri == null || uri.scheme != 'rcl') {
      throw const FormatException('Not an rcl:// pairing link');
    }
    final q = uri.queryParameters;
    final k = q['k'];
    if (k == null) throw const FormatException('Pairing link has no server key');
    final key = base64Url.decode(base64Url.normalize(k));
    if (key.length != 32) throw const FormatException('Pairing link has a bad server key');
    final url = q['u'];
    if (url == null || url.isEmpty) throw const FormatException('Pairing link has no URL');
    return PairLink(
      url: url,
      serverKey: Uint8List.fromList(key),
      code: q['c'] ?? '',
      name: q['n'],
      serverId: q['id'] ?? '',
      rendezvous: q['r'],
      direct: [
        for (final a in (q['l'] ?? '').split(','))
          if (a.trim().isNotEmpty) a.trim(),
      ],
    );
  }
}

/// A Sailfile the server offers a project to start from.
class SailTemplate {
  SailTemplate({required this.id, required this.name, required this.description, required this.content});
  final String id, name, description, content;

  factory SailTemplate.fromJson(Map<String, dynamic> j) => SailTemplate(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    description: j['description'] as String? ?? '',
    content: j['content'] as String? ?? '',
  );
}

class RpcException implements Exception {
  /// session.create in Docker mode, for a project without a Sailfile.
  static const sailfileMissing = 'sailfile_missing';

  RpcException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

class GitHubStatus {
  GitHubStatus({required this.loggedIn, this.login, this.error});
  final bool loggedIn;
  final String? login;
  final String? error;

  factory GitHubStatus.fromJson(Map<String, dynamic> j) => GitHubStatus(
    loggedIn: j['loggedIn'] as bool? ?? false,
    login: j['login'] as String?,
    error: j['error'] as String?,
  );
}

class GitHubRepo {
  GitHubRepo({
    required this.fullName,
    required this.name,
    required this.owner,
    required this.private,
    this.description,
    this.language,
    this.updatedAt,
    this.projectId,
  });
  final String fullName;
  final String name;
  final String owner;
  final bool private;
  final String? description;
  final String? language;
  final DateTime? updatedAt;

  /// The project already cloned from this repository, if any.
  final String? projectId;

  factory GitHubRepo.fromJson(Map<String, dynamic> j) => GitHubRepo(
    fullName: j['fullName'] as String,
    name: j['name'] as String? ?? '',
    owner: j['owner'] as String? ?? '',
    private: j['private'] as bool? ?? false,
    description: j['description'] as String?,
    language: j['language'] as String?,
    updatedAt: _time(j['updatedAt']),
    projectId: (j['projectId'] as String?)?.isEmpty ?? true ? null : j['projectId'] as String,
  );
}

/// Where repositories are browsed from: the account, an organization,
/// or what others shared with the account.
class GitHubOwner {
  GitHubOwner({required this.kind, this.login});
  final String kind;
  final String? login;

  bool get shared => kind == 'shared';
  String get label => login ?? '공유받은 저장소';

  factory GitHubOwner.fromJson(Map<String, dynamic> j) =>
      GitHubOwner(kind: j['kind'] as String, login: j['login'] as String?);

  @override
  bool operator ==(Object other) => other is GitHubOwner && other.kind == kind && other.login == login;

  @override
  int get hashCode => Object.hash(kind, login);
}

/// Claude Code's permission modes.
/// A slash command offered when typing "/" in the composer.
class SlashCommand {
  const SlashCommand(
    this.name,
    this.description, {
    this.hint = '',
    this.source = '',
    this.terminal = false,
    this.idleOnly = false,
  });

  /// Without the slash.
  final String name;
  final String description;

  /// Arguments it takes, e.g. `<path>`.
  final String hint;

  /// '' for Claude Code's own commands, else 'project', 'user', 'plugin'
  /// or 'synced' (skills from claude.ai).
  final String source;

  /// Answers with a screen shown only in the terminal.
  final bool terminal;

  /// The agent refuses it while it works (Codex's /compact).
  final bool idleOnly;

  /// Needs arguments before it can run.
  bool get needsArgs => hint.startsWith('<');

  factory SlashCommand.fromJson(Map<String, dynamic> j) => SlashCommand(
    j['name'] as String,
    j['description'] as String? ?? '',
    hint: j['hint'] as String? ?? '',
    source: j['source'] as String? ?? '',
    terminal: j['terminal'] as bool? ?? false,
    idleOnly: j['idleOnly'] as bool? ?? false,
  );
}

abstract final class PermissionMode {
  static const ask = 'default';
  static const acceptEdits = 'acceptEdits';
  static const plan = 'plan';
  static const bypass = 'bypassPermissions';
  static const auto = 'auto';

  /// The ordinary modes, in menu order; bypass is listed apart.
  static const regular = [ask, acceptEdits, plan, auto];

  static String label(String? mode) => switch (mode) {
    ask => '매번 묻기',
    acceptEdits => '편집 자동 허용',
    plan => '계획 모드',
    auto => '자동',
    bypass => '권한 건너뛰기',
    _ => '기본값',
  };

  /// [label] in a few letters, for a phone's input row.
  static String shortLabel(String? mode) => switch (mode) {
    ask => '묻기',
    acceptEdits => '편집 허용',
    plan => '계획',
    auto => '자동',
    bypass => '건너뛰기',
    _ => '기본',
  };

  static String describe(String mode) => switch (mode) {
    ask => '편집과 명령마다 허용을 묻습니다',
    acceptEdits => '파일 편집은 묻지 않고, 명령은 묻습니다',
    plan => '읽기만 하면서 계획을 세웁니다',
    auto => '위험도에 따라 승인 여부를 판단합니다',
    bypass => '모든 도구를 묻지 않고 실행합니다. 격리된 환경에서만 쓰세요.',
    _ => '',
  };
}

/// A plain shell sailboat runs in a project's folder. Its terminal is
/// `shell:<id>`.
class ShellInfo {
  ShellInfo({required this.id, this.projectId, this.cwd = '', this.shell = '', this.startedAt});
  final String id;
  final String? projectId;
  final String cwd, shell;
  final DateTime? startedAt;

  String get terminalId => 'shell:$id';

  factory ShellInfo.fromJson(Map<String, dynamic> j) => ShellInfo(
    id: j['id'] as String,
    projectId: j['projectId'] as String?,
    cwd: j['cwd'] as String? ?? '',
    shell: j['shell'] as String? ?? '',
    startedAt: DateTime.tryParse(j['startedAt'] as String? ?? '')?.toLocal(),
  );
}

/// A port on the server Claude showed the user: a server it started.
class SharedPort {
  SharedPort({required this.port, this.label = '', this.path = '/'});
  final int port;
  final String label, path;

  factory SharedPort.fromJson(Map<String, dynamic> j) => SharedPort(
    port: (j['port'] as num).toInt(),
    label: j['label'] as String? ?? '',
    path: j['path'] as String? ?? '/',
  );
}

/// A coding agent the server can run (agent.list).
class CodingAgent {
  CodingAgent({required this.id, required this.name, this.installed = false, bool? chat})
    : chat = chat ?? id == 'claude';
  final String id, name;
  final bool installed;

  /// Its sessions show as a chat, not only their terminal.
  final bool chat;
  bool get claude => id == 'claude';

  factory CodingAgent.fromJson(Map<String, dynamic> j) => CodingAgent(
    id: j['id'] as String,
    name: j['name'] as String? ?? j['id'] as String,
    installed: j['installed'] as bool? ?? false,
    chat: j['chat'] as bool?,
  );
}

/// How much of an agent's subscription limits the server's account used.
class AgentUsage {
  AgentUsage({required this.agent, this.plan, this.windows = const [], this.updatedAt, this.error, this.account, this.note});
  final String agent;

  /// Whose it is, where Claude Code has several accounts.
  final ClaudeAccount? account;

  /// Tells its row from the others.
  String get key => account == null ? agent : '$agent@${account!.id}';
  final String? plan;
  final List<UsageWindow> windows;
  final DateTime? updatedAt;
  final String? error;

  /// In short why there are no figures (a row kept for its account).
  final String? note;

  factory AgentUsage.fromJson(Map<String, dynamic> j) => AgentUsage(
    agent: j['agent'] as String,
    plan: j['plan'] as String?,
    windows: [for (final w in (j['windows'] as List? ?? const [])) UsageWindow.fromJson(w as Map<String, dynamic>)],
    updatedAt: DateTime.tryParse(j['updatedAt'] as String? ?? '')?.toLocal(),
    error: j['error'] as String?,
  );
}

/// One limit: [usedPercent] of a window of [minutes], until [resetsAt].
class UsageWindow {
  UsageWindow({required this.minutes, required this.usedPercent, this.resetsAt, this.label = ''});
  final int minutes;
  final double usedPercent;
  final DateTime? resetsAt;

  /// What it limits, where an agent has several of one length: "Gemini".
  final String label;

  factory UsageWindow.fromJson(Map<String, dynamic> j) => UsageWindow(
    minutes: (j['minutes'] as num?)?.toInt() ?? 0,
    usedPercent: (j['usedPercent'] as num?)?.toDouble() ?? 0,
    resetsAt: switch (DateTime.tryParse(j['resetsAt'] as String? ?? '')) {
      final t? when t.year > 1 => t.toLocal(),
      _ => null,
    },
    label: j['label'] as String? ?? '',
  );
}

/// The percent used at a time (usage.history).
class UsagePoint {
  const UsagePoint(this.t, this.p);
  final DateTime t;
  final double p;

  factory UsagePoint.fromJson(Map<String, dynamic> j) => UsagePoint(
    DateTime.fromMillisecondsSinceEpoch(((j['t'] as num?)?.toInt() ?? 0) * 1000),
    (j['p'] as num?)?.toDouble() ?? 0,
  );
}

/// One window's history, oldest point first.
class UsageSeries {
  const UsageSeries({required this.minutes, this.label = '', this.points = const []});
  final int minutes;
  final String label;
  final List<UsagePoint> points;

  factory UsageSeries.fromJson(Map<String, dynamic> j) => UsageSeries(
    minutes: (j['minutes'] as num?)?.toInt() ?? 0,
    label: j['label'] as String? ?? '',
    points: [for (final p in (j['points'] as List? ?? const [])) UsagePoint.fromJson(p as Map<String, dynamic>)],
  );
}

/// An agent's usage over time: a series per window.
List<UsageSeries> parseUsageHistory(Object? j) => [
  if (j is Map)
    for (final w in (j['windows'] as List? ?? const [])) UsageSeries.fromJson(w as Map<String, dynamic>),
];

/// A page Claude published on claude.ai (its Artifact tool).
class ArtifactInfo {
  ArtifactInfo({required this.url, this.title, this.version = 0, this.updatedAt});
  final String url;
  final String? title;
  final int version;
  final DateTime? updatedAt;

  factory ArtifactInfo.fromJson(Map<String, dynamic> j) => ArtifactInfo(
    url: j['url'] as String,
    title: j['title'] as String?,
    version: (j['version'] as num?)?.toInt() ?? 0,
    updatedAt: _time(j['updatedAt']),
  );
}

/// What a session wants the user to know about, as the server tells every
/// connected device (the "alert" push).
enum AlertKind {
  /// A turn finished normally.
  done,

  /// A turn finished, but subagents or workflows it started still run.
  background,

  /// The agent asks the user something, or waits for a choice in a menu.
  question,

  /// A tool wants permission, or the folder is not trusted yet.
  permission,

  /// The turn stopped because of an error.
  error,
}

class SessionAlert {
  SessionAlert({required this.sessionId, required this.kind, this.title = '', this.detail = '', this.time});

  final String sessionId;
  final AlertKind kind;

  /// The session's title.
  final String title;

  /// The specifics, empty when there are none: the reply's first line, the
  /// question, the tool asking, the error.
  final String detail;
  final DateTime? time;

  /// Null for a kind this app does not know, from a newer server.
  static SessionAlert? fromJson(Map<String, dynamic> j) {
    final kind = AlertKind.values.where((k) => k.name == j['kind']).firstOrNull;
    final id = j['sessionId'];
    if (kind == null || id is! String || id.isEmpty) return null;
    return SessionAlert(
      sessionId: id,
      kind: kind,
      title: j['title'] as String? ?? '',
      detail: j['detail'] as String? ?? '',
      time: _time(j['time']),
    );
  }
}

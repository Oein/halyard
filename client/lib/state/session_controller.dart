// The client side of one session: its timeline, pending questions, input
// and terminal.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../core/connection.dart' show newOperationId;
import '../core/models.dart';
import '../core/transfer.dart';
import '../core/upload_webp.dart';
import '../platform/background_transfer.dart';
import 'server_conn.dart';

// Keep the worker's closure outside the upload callback, including in AOT.
@pragma('vm:never-inline')
Future<String> _encodeLargeUploadPiece(Uint8List piece) => compute(base64Encode, piece);

/// One file going up for the next message, as the input shows it.
class UploadJob {
  UploadJob(this.source);
  final UploadSource source;
  String get name => source.name;

  /// How much is up, 0 to 1; null before the first piece.
  final progress = ValueNotifier<double?>(null);
  bool cancelled = false;
}

/// Part of a subagent's timeline, as `session.agent` replies. [mark] names
/// the timeline up to the last of [events]; a server from before paging
/// sends none, and every event. [reset]: [events] replace what came before.
typedef AgentPage = ({AgentInfo agent, List<TimelineEvent> events, String? mark, bool hasOlder, bool reset});

class UploadCancelled implements Exception {
  const UploadCancelled();
  @override
  String toString() => '올리기를 취소했습니다';
}

class SessionController extends ChangeNotifier {
  /// Files up for the next message, as (upload id, name), and those still
  /// going up, oldest first. Kept here rather than in the view, so going
  /// to another tab and back finds them, and the uploads go on.
  final List<(String id, String name)> attachments = [];
  final List<UploadJob> uploads = [];
  bool get uploading => uploads.isNotEmpty;

  /// Sends [files] up one after another, each becoming an attachment.
  /// Returns the errors of those that failed (not those cancelled).
  Future<List<Object>> addUploads(List<UploadSource> files, {bool imagesAsWebp = false}) async {
    final jobs = [for (final f in files) UploadJob(f)];
    uploads.addAll(jobs);
    notifyListeners();
    final errors = <Object>[];
    // More than a piece takes a while: kept going while the app is not in
    // front, where the system has a way (see BackgroundTransfer).
    var size = 0;
    for (final f in files) {
      try {
        size += await f.length();
      } catch (_) {}
    }
    final shown = size > transferPiece
        ? BackgroundTransfer.start(
            files.length == 1 ? '${files.single.name} 올리는 중' : '파일 ${files.length}개 올리는 중',
            size: size,
          )
        : null;
    try {
      for (final job in jobs) {
        if (job.cancelled) continue;
        try {
          final source = imagesAsWebp ? await webpUploadSource(job.source) : job.source;
          if (job.cancelled) continue;
          final id = await upload(
            source,
            progress: (p) => job.progress.value = p,
            cancelled: () => job.cancelled,
            detail: (at) => shown?.update(at, label: '${source.name} 올리는 중'),
          );
          if (!job.cancelled) attachments.add((id, source.name));
        } on UploadCancelled {
          // as asked
        } catch (e) {
          errors.add(e);
        } finally {
          uploads.remove(job);
          notifyListeners();
        }
      }
    } finally {
      unawaited(shown?.end());
    }
    return errors;
  }

  /// Stops every file still going up (the one under way after its piece).
  void cancelUploads() {
    for (final j in uploads) {
      j.cancelled = true;
    }
    uploads.removeWhere((j) => j.cancelled);
    notifyListeners();
  }

  /// Stops [job] alone: one waiting is skipped, the one under way stops
  /// after its piece and is not attached; the others go on.
  void cancelUpload(UploadJob job) {
    job.cancelled = true;
    uploads.remove(job);
    notifyListeners();
  }

  void removeAttachment((String, String) a) => removeAttachments([a]);

  /// Those sent with a message.
  void removeAttachments(Iterable<(String, String)> sent) {
    final gone = sent.toSet();
    attachments.removeWhere(gone.contains);
    notifyListeners();
  }

  SessionController(this._server, this.id, this.info);

  final ServerConn _server;

  /// The server the session runs on.
  ServerConn get server => _server;
  final String id;
  SessionInfo? info;

  /// Events in seq order, without gaps between the first and the last.
  final List<TimelineEvent> events = [];
  String _transcriptId = '';
  bool loading = false;
  bool loadingOlder = false;
  bool removed = false;
  String? error;
  final Map<String, PermissionRequest> _pending = {};

  bool get hasOlder => events.isNotEmpty && events.first.seq > 1;
  List<PermissionRequest> get pending =>
      _pending.values.toList()..sort((a, b) => (a.createdAt ?? DateTime(0)).compareTo(b.createdAt ?? DateTime(0)));
  bool get running => info?.running ?? false;
  bool get fresh => info?.fresh ?? false;
  bool get busy => info?.state == SessionState.working || info?.state == SessionState.waiting;

  /// Results by tool use id, so a tool call can render with its output.
  final Map<String, TimelineEvent> results = {};

  /// /btw side questions, oldest first.
  final List<Btw> btws = [];

  /// Goal events from before the first page, sent with it: the goal may
  /// have been set long before what [events] has of the session.
  List<TimelineEvent> _earlierGoals = const [];

  /// What the session's goal is worked out from ([Goal.latest]): the goal
  /// events before [events], then [events].
  Iterable<TimelineEvent> get goalEvents {
    final first = events.firstOrNull?.seq;
    return _earlierGoals.where((e) => first == null || e.seq < first).followedBy(events);
  }

  /// Goes up whenever [events], [results] or [btws] change, so what is
  /// built from them is built again only then.
  int revision = 0;

  void updateBtw(Btw b) {
    final i = btws.indexWhere((x) => x.id == b.id);
    i < 0 ? btws.add(b) : btws[i] = b;
    revision++;
    notifyListeners();
  }

  // While a subscribe is in flight, live events are held back: applied
  // before the snapshot, a newer event would make the snapshot's older ones
  // look like duplicates.
  bool _syncing = false;
  final List<TimelineEvent> _held = [];

  // A resync asked for while one runs is not dropped: it runs again once
  // that one ends. One begun on a connection since gone (its reply may
  // never come) is given up for one on the new connection, which is the
  // only one the server pushes this session's events on once subscribed.
  int _syncGen = 0;
  Object? _syncLink;
  bool _syncAgain = false;
  Timer? _syncRetry;

  /// (Re)subscribes, fetching only what is missing.
  Future<void> resync() async {
    final link = _server.link;
    if (_syncing && identical(link, _syncLink)) {
      _syncAgain = true;
      return;
    }
    _syncRetry?.cancel();
    _syncRetry = null;
    final gen = ++_syncGen;
    _syncing = true;
    _syncLink = link;
    _syncAgain = false;
    loading = events.isEmpty;
    error = null;
    notifyListeners();
    var timedOut = false;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final since = events.isEmpty ? 0 : events.last.seq;
        final r = await _server.call('session.subscribe', {'id': id, 'sinceSeq': since}) as Map<String, dynamic>;
        if (gen != _syncGen || removed) return; // given up for a newer one
        final s = SessionInfo.fromJson(r['session'] as Map<String, dynamic>);
        final evs = [for (final e in r['events'] as List) TimelineEvent.fromJson(e as Map<String, dynamic>)];
        // A different transcript, or a different view of it (sailboat names
        // the view by how much a rewind left out): fetch it whole. Within
        // the same view, numbers missing between events are what a rewind
        // left out, not events missed.
        if (s.transcriptId != _transcriptId) {
          events.clear();
          results.clear();
          revision++;
          _transcriptId = s.transcriptId;
          if (since != 0) continue; // fetch it from the start
        }
        // Sent with a first page only; a later one adds to what is here.
        if (since == 0) {
          _earlierGoals = [
            for (final e in r['goals'] as List? ?? const []) TimelineEvent.fromJson(e as Map<String, dynamic>),
          ];
        }
        updateInfo(s);
        btws
          ..clear()
          ..addAll([for (final b in r['btws'] as List? ?? const []) Btw.fromJson(b as Map<String, dynamic>)]);
        revision++;
        _append(evs, whole: true);
        break;
      }
    } catch (e) {
      if (gen == _syncGen) {
        error = e.toString();
        timedOut = e is TimeoutException;
      }
    } finally {
      if (gen == _syncGen) {
        _syncing = false;
        _syncLink = null;
        loading = false;
        final held = List.of(_held);
        _held.clear();
        if (held.isNotEmpty) addEvents(held);
        if (!removed && _server.connected) {
          if (_syncAgain) {
            _syncAgain = false;
            unawaited(resync());
          } else if (timedOut) {
            // The connection is up but the reply never came: the
            // subscription may not have been made, and with none no event
            // arrives to show a gap. Ask again.
            _syncRetry = Timer(const Duration(seconds: 3), () {
              _syncRetry = null;
              if (!removed) unawaited(resync());
            });
          }
        }
        notifyListeners();
      }
    }
  }

  Future<void> loadOlder() async {
    if (!hasOlder || loadingOlder) return;
    loadingOlder = true;
    notifyListeners();
    try {
      final transcript = _transcriptId;
      final before = events.first.seq;
      final r = await _server.call('session.events', {
        'id': id,
        'beforeSeq': before,
        'limit': 200,
      }) as List;
      if (_transcriptId != transcript || events.isEmpty || events.first.seq != before) return;
      final older = [
        for (final e in r) TimelineEvent.fromJson(e as Map<String, dynamic>),
      ];
      events.insertAll(0, older);
      for (final e in older) {
        _index(e);
      }
      revision++;
    } catch (e) {
      error = e.toString();
    } finally {
      loadingOlder = false;
      notifyListeners();
    }
  }

  void _index(TimelineEvent e) {
    if (e.kind == EventKind.toolResult && e.toolUseId != null) results[e.toolUseId!] = e;
  }

  /// Adds live events from the server.
  void addEvents(List<TimelineEvent> evs) {
    if (_syncing) {
      _held.addAll(evs);
      return;
    }
    _append(evs);
  }

  /// Adds [evs] after the events there are. [whole] means they are all the
  /// server has after them, so a gap in their numbers is part of the
  /// conversation (rewound turns left out) rather than events missed.
  void _append(List<TimelineEvent> evs, {bool whole = false}) {
    var changed = false;
    for (final e in evs) {
      if (events.isNotEmpty && e.seq <= events.last.seq) continue; // duplicate
      if (!whole && events.isNotEmpty && e.seq != events.last.seq + 1) {
        // A gap: fetch what we missed.
        unawaited(resync());
        return;
      }
      events.add(e);
      _index(e);
      changed = true;
    }
    if (changed) {
      revision++;
      notifyListeners();
    }
  }

  /// Waiting on a prompt only the terminal can answer: the session waits,
  /// but nothing is pending here. Set after a moment, so the gap between an
  /// answer and the state update that follows it does not flash it.
  bool terminalPrompt = false;
  Timer? _promptTimer;

  void _checkTerminalPrompt() {
    final stuck = running && info?.state == SessionState.waiting && _pending.isEmpty;
    if (!stuck) {
      _promptTimer?.cancel();
      _promptTimer = null;
      terminalPrompt = false;
    } else if (!terminalPrompt) {
      _promptTimer ??= Timer(const Duration(milliseconds: 1500), () {
        _promptTimer = null;
        terminalPrompt = true;
        notifyListeners();
      });
    }
  }

  @override
  void dispose() {
    _promptTimer?.cancel();
    _syncRetry?.cancel();
    super.dispose();
  }

  void updateInfo(SessionInfo s) {
    // /clear (or a resume) moved the session to a new transcript, numbered
    // from 1 again: the live events would all look like duplicates.
    if (!_syncing && s.transcriptId != _transcriptId) {
      if (_transcriptId.isNotEmpty || events.isNotEmpty) {
        unawaited(resync());
      } else {
        // An agent's transcript found after the app subscribed (Codex's
        // rollout): its events come from the start anyway. Kept, so that
        // the next switch (a Codex rewind's segment) fetches it again.
        _transcriptId = s.transcriptId;
      }
    }
    final was = info;
    info = s;
    _pending
      ..clear()
      ..addEntries(s.pending.map((p) => MapEntry(p.requestId, p)));
    if (!s.running) {
      _terminalAttached = false;
    } else if (was != null && !was.running) {
      // Claude started again: a new process, which the open terminal
      // must attach to (and size) afresh.
      reattachTerminal();
    }
    _checkTerminalPrompt();
    notifyListeners();
  }

  void addPending(PermissionRequest r) {
    _pending[r.requestId] = r;
    _checkTerminalPrompt();
    notifyListeners();
  }

  void removePending(String requestId) {
    if (_pending.remove(requestId) == null) return;
    _checkTerminalPrompt();
    notifyListeners();
  }

  void markRemoved() {
    removed = true;
    notifyListeners();
  }

  // Actions.

  /// Sends a message; the first one also starts a fresh session, which
  /// can take a while (trusting the folder, making the worktree).
  Future<void> send(String text, {List<String> attachments = const []}) => _server.call('session.input', {
    'id': id,
    'text': text,
    if (attachments.isNotEmpty) 'attachments': attachments,
  }, const Duration(minutes: 2));

  List<SlashCommand>? _commands;
  String? _commandsFor;

  /// What the slash commands depend on: the agent (each has its own), for
  /// Codex the model (its service tiers, /fast), and for pi whether it runs
  /// (only then does it tell its skills and extensions' commands).
  String get commandsKey =>
      '${info?.agent ?? ''}|${info?.agent == 'codex' ? info?.model ?? '' : ''}${info?.agent == 'pi' ? info?.running : ''}';

  /// Slash commands for this session: Claude Code's own, then the
  /// project's and the user's custom commands and skills; Codex's own for
  /// Codex.
  Future<List<SlashCommand>> commands() async {
    final key = commandsKey;
    if (_commands != null && _commandsFor == key) return _commands!;
    final r = await _server.call('session.commands', {'id': id}) as List;
    _commandsFor = key;
    return _commands = [for (final c in r) SlashCommand.fromJson(c as Map<String, dynamic>)];
  }

  Future<List<SlashCommand>>? _skillRequest;
  String? _skillsCwd;
  DateTime? _skillsAt;

  /// Codex's enabled skills for the current working directory. Keystrokes
  /// share the same lookup, including while Codex is starting.
  Future<List<SlashCommand>> skills() {
    final cached = _skillRequest;
    final now = DateTime.now();
    if (cached != null && _skillsCwd == info?.cwd && now.difference(_skillsAt!) < const Duration(seconds: 30)) {
      return cached;
    }
    _skillsCwd = info?.cwd;
    _skillsAt = now;
    return _skillRequest = _server.call('session.skills', {'id': id}).then((r) {
      return [for (final skill in r as List) SlashCommand.fromJson(skill as Map<String, dynamic>)];
    });
  }

  /// Files and folders in the session's folder matching [query], for "@"
  /// mentions: paths relative to it, folders ending in "/".
  Future<List<String>> completeFiles(String query) async {
    final r = await _server.call('fs.complete', {'sessionId': id, 'query': query}) as List;
    return [for (final m in r) (m as Map<String, dynamic>)['path'] as String];
  }

  /// One subagent and the newest page of its timeline; all that came after
  /// [mark], or the page before [beforeSeq], when given. Its events are all
  /// sidechain ones; here they are the main line.
  Future<AgentPage> agent(String agentId, {String? mark, int? beforeSeq}) async {
    final r = await _server.call('session.agent', {
      'id': id,
      'agentId': agentId,
      'limit': beforeSeq == null ? 300 : 200,
      'mark': ?mark,
      'beforeSeq': ?beforeSeq,
    }) as Map<String, dynamic>;
    return (
      agent: AgentInfo.fromJson(r['agent'] as Map<String, dynamic>),
      events: [
        for (final e in r['events'] as List) TimelineEvent.fromJson({...e as Map<String, dynamic>, 'sidechain': false}),
      ],
      mark: r['mark'] as String?,
      hasOlder: r['hasOlder'] as bool? ?? false,
      reset: r['reset'] as bool? ?? false,
    );
  }

  /// A background task and the end of its output.
  Future<(TaskInfo, String, bool)> taskOutput(String taskId) async {
    final r = await _server.call('task.output', {'sessionId': id, 'taskId': taskId}) as Map<String, dynamic>;
    return (
      TaskInfo.fromJson(r['task'] as Map<String, dynamic>),
      r['text'] as String? ?? '',
      r['truncated'] as bool? ?? false,
    );
  }

  Future<void> setWorktree(bool on) => _server.call('session.setWorktree', {'id': id, 'on': on});

  final Map<String, Future<Uint8List>> _files = {};

  /// A file attached to this session, fetched once.
  Future<Uint8List> download(String file) => _files[file] ??= () async {
    try {
      final r = await _server.call('upload.get', {'sessionId': id, 'id': file}, const Duration(minutes: 2)) as Map;
      return base64Decode(r['data'] as String);
    } catch (_) {
      _files.remove(file);
      rethrow;
    }
  }();

  /// A file on the server, e.g. an image Claude read, fetched once for
  /// each call [at] that read it, as it may be written over in between.
  Future<Uint8List> readPath(String path, String at) {
    final key = '\u0000$at\u0000$path';
    return _files[key] ??= () async {
      try {
        return await _server.readFile(path, session: id);
      } catch (_) {
        _files.remove(key);
        rethrow;
      }
    }();
  }

  /// Attaches [src] to the session in pieces and returns its upload id.
  /// [detail] learns the same as [progress] with its sizes and speed, and
  /// when the upload waits for its connection.
  Future<String> upload(
    UploadSource src, {
    void Function(double done)? progress,
    bool Function()? cancelled,
    void Function(TransferProgress at)? detail,
  }) async {
    String? upId, name;
    final startId = newOperationId().replaceAll('-', '');
    // A piece whose connection went is sent again when that is back: the
    // file goes on where it was.
    await _server.sendFile(
      src,
      (piece, offset, last) async {
        if (cancelled?.call() ?? false) throw const UploadCancelled();
        if (offset == 0) upId = null;
        name ??= uploadName(src.name, piece);
        final data = piece.length >= (256 << 10) ? await _encodeLargeUploadPiece(piece) : base64Encode(piece);
        if (cancelled?.call() ?? false) throw const UploadCancelled();
        final r = await _server.call('upload.put', {
          'sessionId': id,
          'name': name,
          'data': data,
          'id': ?upId,
          if (offset == 0) 'startId': startId,
          if (offset > 0) 'offset': offset,
          if (!last) 'more': true,
        }, const Duration(minutes: 2)) as Map<String, dynamic>;
        upId = r['id'] as String;
      },
      progress: (at) {
        // The ring stays where it is while the upload waits.
        if (!at.waiting) progress?.call(at.fraction ?? 0);
        detail?.call(at);
      },
      stop: cancelled,
    );
    return upId!;
  }

  /// Takes the session back to before the prompt [uuid] (Esc Esc in
  /// Claude Code): [restore] is "Restore code and conversation",
  /// "Restore conversation" or "Restore code". Returns the prompt's text.
  Future<String> rewind(String uuid, String restore) async {
    final r = await _server.call('session.rewind', {
      'id': id,
      'uuid': uuid,
      'restore': restore,
    }, const Duration(seconds: 45)) as Map<String, dynamic>;
    return r['text'] as String? ?? '';
  }

  /// Sends the messages queued while Claude works at once, cutting its
  /// turn short (Ctrl+X Ctrl+S in Claude Code).
  Future<void> sendNow() => _server.call('session.sendNow', {'id': id});

  /// Takes [text] out of the messages queued while Claude works; the
  /// others go on waiting, and so does Claude's turn.
  Future<void> dropQueued(String text) =>
      _server.call('session.dropQueued', {'id': id, 'text': text}, const Duration(seconds: 30));

  Future<void> setFast(bool enabled) async {
    final result = await _server.call(
      'session.setFast',
      {'id': id, 'enabled': enabled},
      const Duration(seconds: 20),
    ) as Map<String, dynamic>;
    updateInfo(SessionInfo.fromJson(result));
  }

  Future<void> setMode(String mode) =>
      _server.call('session.setMode', {'id': id, 'mode': mode}, const Duration(seconds: 15));
  Future<void> interrupt() => _server.call('session.interrupt', {'id': id});
  Future<void> key(String key) => _server.call('session.key', {'id': id, 'key': key});
  Future<void> kill() => _server.call('session.kill', {'id': id});
  Future<void> resume() async {
    final r = await _server.call('session.resume', {'id': id});
    updateInfo(SessionInfo.fromJson(r as Map<String, dynamic>));
  }

  Future<void> rename(String title) => _server.call('session.rename', {'id': id, 'title': title});
  Future<void> archive(bool archived) => _server.call('session.archive', {'id': id, 'archived': archived});
  Future<void> delete() => _server.call('session.delete', {'id': id});
  Future<void> promote(String name, {String? path}) =>
      _server.call('session.promote', {'id': id, 'name': name, if (path != null && path.isNotEmpty) 'path': path});

  Future<void> respond(
    PermissionRequest r, {
    required String behavior,
    String? message,
    Map<String, String>? answers,
    int? applySuggestion,
    int? option,
  }) async {
    await _server.call('permission.respond', {
      'sessionId': r.sessionId,
      'requestId': r.requestId,
      'behavior': behavior,
      if (message != null && message.isNotEmpty) 'message': message,
      if (answers != null) 'answers': answers,
      if (applySuggestion != null) 'applySuggestion': applySuggestion,
      'option': ?option,
    });
    removePending(r.requestId);
  }

  // Terminal.

  Terminal? _terminal;
  bool _terminalAttached = false;
  DateTime _sizeClaimed = DateTime(0);

  Terminal get terminal => _terminal ??= Terminal(maxLines: 5000)
    // A program putting text on the clipboard (OSC 52: Claude Code's /copy
    // and its own selection): this device's clipboard. Not while the
    // screen so far is replayed on attaching, which would put old copies
    // back.
    ..onPrivateOSC = (code, args) {
      if (code != '52' || _replaying || args.length < 2 || args.last == '?') return;
      try {
        final text = utf8.decode(base64Decode(args.last), allowMalformed: true);
        if (text.isNotEmpty) unawaited(Clipboard.setData(ClipboardData(text: text)));
      } on FormatException {
        // not base64
      }
    }
    ..onOutput = (data) {
      // Another device may have resized the terminal to its own screen
      // since; typing here claims it back (the server skips a resize to
      // the size it already has).
      final params = <String, dynamic>{
        'id': id,
        'data': base64Encode(utf8.encode(data)),
      };
      final now = DateTime.now();
      if (_terminalAttached &&
          now.difference(_sizeClaimed) > const Duration(seconds: 2)) {
        _sizeClaimed = now;
        final t = _terminal!;
        if (_server.info?.terminalInputSize == true) {
          params['cols'] = t.viewWidth;
          params['rows'] = t.viewHeight;
        } else {
          unawaited(
            _server
                .call('terminal.resize', {
                  'id': id,
                  'cols': t.viewWidth,
                  'rows': t.viewHeight,
                })
                .catchError((_) {}),
          );
        }
      }
      unawaited(_server.call('terminal.input', params).catchError((_) {}));
    }
    ..onResize = (w, h, pw, ph) {
      if (_terminalAttached) {
        unawaited(_server.call('terminal.resize', {'id': id, 'cols': w, 'rows': h}).catchError((_) {}));
      } else {
        _resizedUnattached = true;
      }
    };

  /// Terminal views showing this session; it stays attached while any is.
  int _terminalViews = 0;
  Future<void>? _attaching;

  /// The terminal changed size while the server was not told. That cuts a
  /// full-screen program's screen even if the size came back since, and the
  /// program, which saw no change, would draw only over parts of it: the
  /// server is asked to have it repaint.
  bool _resizedUnattached = false;

  bool _recentReplay = true;

  Future<void> attachTerminal({bool recent = true}) async {
    // A user switching back to full scrollback needs a fresh snapshot.
    if (_recentReplay && !recent) {
      _terminalGeneration = null;
      _terminalOffset = null;
    }
    _recentReplay = recent;
    _terminalViews++;
    await _attachTerminal();
  }

  Future<void> _attachTerminal() => _attaching ??= () async {
    try {
      final t = terminal;
      final redraw = _resizedUnattached;
      _resizedUnattached = false;
      try {
        await _server.call('terminal.attach', {
          'id': id,
          'cols': t.viewWidth,
          'rows': t.viewHeight,
          if (_recentReplay) 'recent': true,
          'generation': ?_terminalGeneration,
          'offset': ?_terminalOffset,
          if (redraw) 'redraw': true,
        });
      } catch (_) {
        _resizedUnattached |= redraw;
        rethrow;
      }
      _terminalAttached = true;
      // The view can be laid out again while attaching; that resize was
      // not sent, so send the size it has now.
      if (_resizedUnattached) {
        _resizedUnattached = false;
        unawaited(
          _server
              .call('terminal.resize', {'id': id, 'cols': t.viewWidth, 'rows': t.viewHeight, 'redraw': true})
              .catchError((_) {}),
        );
      }
    } finally {
      _attaching = null;
    }
  }();

  /// Attaches the open terminal again: after a reconnect, or when Claude
  /// starts again in a new process.
  void reattachTerminal() async {
    // A connection may close while its attach RPC is still in flight.
    // Wait for it to settle before starting an attach on the new route.
    try {
      await _attaching;
    } catch (_) {}
    if (_terminalViews == 0) return;
    _terminalAttached = false;
    unawaited(_attachTerminal().catchError((_) {}));
  }

  Future<void> detachTerminal() async {
    if (_terminalViews > 0) _terminalViews--;
    if (_terminalViews > 0) return;
    try {
      await _attaching;
    } catch (_) {}
    if (_terminalViews > 0 || !_terminalAttached) return;
    _terminalAttached = false;
    await _server.call('terminal.detach', {'id': id}).catchError((_) {});
  }

  ByteConversionSink? _decoder;
  String? _terminalGeneration;
  int? _terminalOffset;

  /// The screen so far is being written, on attaching (not live output).
  bool _replaying = false;

  void onTerminalData(TerminalData d) {
    final t = terminal;
    var data = d.data;
    final end = d.offset, had = _terminalOffset;
    if (!d.reset && !d.replay && end != null && had != null && d.generation == _terminalGeneration) {
      // Attaching again while output was on its way: the server sends that
      // output again, from the offset it was given. Drawn twice, it would
      // leave the screen wrong.
      if (end <= had) return;
      final again = had - (end - data.length);
      if (again > 0) data = Uint8List.sublistView(data, again);
    }
    _replaying = d.reset || d.replay;
    if (d.reset || _decoder == null) {
      if (d.reset) {
        // A plain terminal, whatever the last output left on: a sequence
        // cut short, the alternate screen, modes, colors, margins.
        t.write('\x1b\\\x1b[?6;1000;1004;1006;2004;1049l\x1b[?7;25h\x1b[0m\x1b(B\x0f\x1b[r');
        t.altBuffer.clear();
        t.mainBuffer.clear();
        t.setCursor(0, 0);
      }
      // Chunks can end inside a multi-byte character; a chunked decoder
      // carries the partial bytes over to the next chunk.
      _decoder = const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(StringConversionSink.fromStringSink(_TerminalSink(t)));
    }
    _decoder!.add(data);
    _terminalGeneration = d.generation;
    _terminalOffset = d.offset;
    _replaying = false;
  }
}

/// Writes decoded text into the terminal, minus sequences xterm.dart gets
/// wrong. Claude Code sends private-mode CSI sequences such as `ESC[>4;2m`
/// (modifyOtherKeys) and `ESC[>1u` (kitty keyboard); xterm.dart drops the
/// `>` and reads them as SGR underline+dim or as "restore cursor".
class _TerminalSink implements StringSink {
  _TerminalSink(this._t);
  final Terminal _t;
  String _carry = '';

  static final _private = RegExp(r'\x1b\[[<>=?][0-9;]*[mu]');
  // An escape sequence cut off at the end of a chunk.
  static final _partial = RegExp(r'\x1b(\[[0-9;:<>=?]*)?$');

  @override
  void write(Object? obj) {
    final text = '$obj';
    if (_carry.isEmpty && !text.contains('\x1b')) {
      if (text.isNotEmpty) _t.write(text);
      return;
    }
    var s = _carry + text;
    _carry = '';
    final cut = _partial.firstMatch(s);
    if (cut != null) {
      _carry = s.substring(cut.start);
      s = s.substring(0, cut.start);
    }
    if (s.isNotEmpty) _t.write(s.replaceAll(_private, ''));
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) => write(objects.join(separator));
  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));
  @override
  void writeln([Object? obj = '']) => write('$obj\n');
}

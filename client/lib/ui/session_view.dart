import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

import '../app.dart';
import '../core/accounts.dart';
import '../core/models.dart';
import '../core/transfer.dart';
import '../state/alerts.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'accounts.dart';
import 'agents.dart';
import 'attachments.dart';
import 'convert_dialog.dart';
import 'desktop_chrome.dart';
import 'do_not_disturb.dart';
import 'files_screen.dart';
import 'goal.dart';
import 'inspector.dart';
import 'permission_card.dart';
import 'agent_icon.dart';
import 'ports_screen.dart';
import 'notification_center.dart';
import '../state/notices.dart';
import 'share_dialog.dart';
import 'shells.dart';
import 'terminal_screen.dart';
import 'sticky_fold.dart';
import 'tasks.dart';
import 'model_picker.dart';
import 'theme.dart';
import 'plugin_view.dart';
import 'timeline.dart';
import 'widgets.dart';
import 'workflows.dart';
import '../platform/os.dart';

/// Full-screen session, for phones.
class SessionScreen extends StatelessWidget {
  const SessionScreen({super.key, required this.conn, required this.sessionId, this.onOpenSession});
  final ServerConn conn;
  final String sessionId;
  final void Function(String sessionId)? onOpenSession;

  @override
  Widget build(BuildContext context) => SessionView(conn: conn, sessionId: sessionId, onOpenSession: onOpenSession);
}

// Drafts survive switching between sessions.
final _drafts = <String, String>{};

// Big pastes held out of the input, by session: each shows there as its
// placeholder ("[붙여 넣은 텍스트 #1 · 1,234줄]") and goes out in its place.
final _pastes = <String, Map<String, String>>{};

/// A paste at least this long (or [_pasteLines] lines) is held out of the
/// input: laid out in full, every keystroke after it relaid out it all.
const _pasteChars = 20000;
const _pasteLines = 300;

/// Hands [onBig] what one edit inserts when it is a big paste, putting
/// the placeholder it returns there instead. Any paste: a phone keyboard's
/// own comes as an edit from the input method, never through [_paste].
class _BigPaste extends TextInputFormatter {
  _BigPaste(this.onBig);
  final String Function(String text) onBig;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final a = oldValue.text, b = newValue.text;
    // Cheap for every keystroke: only a jump in length is looked at.
    if (b.length - a.length < _pasteLines) return newValue;
    var start = 0;
    final most = min(a.length, b.length);
    while (start < most && a.codeUnitAt(start) == b.codeUnitAt(start)) {
      start++;
    }
    var end = 0;
    while (end < most - start && a.codeUnitAt(a.length - 1 - end) == b.codeUnitAt(b.length - 1 - end)) {
      end++;
    }
    final inserted = b.substring(start, b.length - end);
    if (!_isBig(inserted)) return newValue;
    final token = onBig(inserted);
    final text = b.replaceRange(start, b.length - end, token);
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: start + token.length),
    );
  }
}

bool _isBig(String text) {
  if (text.length >= _pasteChars) return true;
  if (text.length < _pasteLines) return false;
  var lines = 0;
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) == 10 && ++lines >= _pasteLines) return true;
  }
  return false;
}

class SessionView extends StatefulWidget {
  const SessionView({
    super.key,
    required this.conn,
    required this.sessionId,
    this.embedded = false,
    this.inspectorShown = false,
    this.shellOpen = false,
    this.onOpenShell,
    this.onCloseShell,
    this.focusRequest = 0,
    this.onOpenSession,
  });
  final ServerConn conn;
  final String sessionId;

  /// Shown inside the desktop shell rather than as its own route.
  final bool embedded;
  final bool inspectorShown;

  /// Desktop: a shell in the session's folder, as a panel under it.
  final bool shellOpen;
  final VoidCallback? onOpenShell;
  final VoidCallback? onCloseShell;

  /// Shows another session (one converted from this one); without it, as a route of its own.
  final void Function(String sessionId)? onOpenSession;

  /// Changes when the keyboard moved to this view, so typing lands here.
  final int focusRequest;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> with WidgetsBindingObserver {
  late final SessionController ctl = widget.conn.controller(widget.sessionId);
  late final _input = TextEditingController(text: _drafts[widget.sessionId] ?? '');
  final _focus = FocusNode();
  final _scroll = ScrollController();

  /// Files up for the next message, and those going up: the session's
  /// (they outlive this view, so another tab and back keeps them).
  List<(String id, String name)> get _attachments => ctl.attachments;

  /// The attachments' own scroll, when there are more than fit.
  final _chips = ScrollController();

  /// This session's big pastes, by the placeholder that stands for each.
  Map<String, String> get _held => _pastes.putIfAbsent(widget.sessionId, () => {});

  /// Holds [text] out of the input and returns its placeholder.
  String _holdPaste(String text) {
    final lines = '\n'.allMatches(text).length + (text.endsWith('\n') ? 0 : 1);
    var n = _held.length + 1;
    while (_held.keys.any((k) => k.startsWith('[붙여 넣은 텍스트 #$n '))) {
      n++;
    }
    final token = '[붙여 넣은 텍스트 #$n · ${_count(lines)}줄]';
    _held[token] = text;
    return token;
  }

  static String _count(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

  /// [t] with each big paste's placeholder put back to its text.
  String _expandPastes(String t) {
    var out = t;
    for (final e in _held.entries) {
      if (out.contains(e.key)) out = out.replaceAll(e.key, e.value);
    }
    return out;
  }

  late final _bigPaste = _BigPaste(_holdPaste);

  /// Uploads in flight; a message sent meanwhile waits for them.
  bool get _uploading => ctl.uploading;
  bool _sending = false;
  bool _switchingMode = false;
  double _terminalHeight = 320;

  // Slash command suggestions, shown above the composer while the input
  // is a lone "/word".
  final _slashPortal = OverlayPortalController();
  final _slashLink = LayerLink();
  final _slashScroll = ScrollController();
  List<SlashCommand> _commands = const [];
  String? _commandsFor; // ctl.commandsKey they were fetched for
  List<SlashCommand> _matches = const [];
  int _slashIndex = 0;
  String? _slashDismissed;

  /// The range and prefix of an @file or $skill mention being completed.
  (int, int, String)? _mention;
  bool get _suggestingFiles => _mention?.$3 == '@';
  bool get _suggestingSkills => _mention?.$3 == r'$';
  int _mentionAsked = 0;

  /// Shown as the bare Claude Code terminal instead of the chat. The
  /// app remembers it per session; without one (tests) it is kept here.
  bool _termLocal = false;

  /// The session's agent as sentences name it ("Claude", "Codex").
  String get _agentShort => agentName(widget.conn, ctl.info?.agent, short: true);
  String get _agentLong => agentName(widget.conn, ctl.info?.agent);

  bool get _termView {
    // Agents other than Claude Code have no chat to show: their terminal.
    final info = ctl.info;
    if (info != null && !info.chat && !info.fresh) return true;
    return AppScope.maybeOf(context)?.terminalView(widget.sessionId) ?? _termLocal;
  }

  void _setTermView(bool on) {
    final app = context.getInheritedWidgetOfExactType<AppScope>()?.notifier;
    if (app != null) {
      app.setTerminalView(widget.sessionId, on);
    } else {
      setState(() => _termLocal = on);
    }
  }

  /// Claude Code's own screen, for what it answers only there: the
  /// session turned to its terminal view (the same as the toggle).
  void _showClaudeScreen() => _setTermView(true);

  /// Opens a shell in the session's folder: under the conversation on a
  /// desktop, as its own page elsewhere. Not a toggle: it opens (or comes
  /// back to) the session's shell; the panel closes from its own bar.
  Future<void> _openShell() async {
    final info = ctl.info;
    if (info == null || !widget.conn.connected) return;
    if (widget.onOpenShell != null) {
      widget.onOpenShell!();
      return;
    }
    final shell = await guard(context, () => widget.conn.sessionShell(widget.sessionId, info.cwd));
    if (shell != null && mounted) await showShellTerminal(context, widget.conn, shell, title: info.title);
  }

  /// The keyboard coming up or going changes the window's metrics only;
  /// below a Scaffold nothing else rebuilds the input for it.
  @override
  void didChangeMetrics() {
    if (!isDesktop && mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _input.addListener(() {
      _drafts[widget.sessionId] = _input.text;
      _updateSlash();
    });
    _focus.addListener(_updateSlash);
    _focus.onKeyEvent = (node, event) {
      if (_slashPortal.isShowing && !_input.value.composing.isValid) {
        final r = _slashKey(event);
        if (r != null) return r;
      }
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      // Enter sends on desktop; Shift+Enter makes a new line.
      if (isDesktop && event.logicalKey == LogicalKeyboardKey.enter && !HardwareKeyboard.instance.isShiftPressed) {
        _sendWhenSettled();
        return KeyEventResult.handled;
      }
      final paste = Os.macKeys
          ? HardwareKeyboard.instance.isMetaPressed
          : HardwareKeyboard.instance.isControlPressed;
      if (paste && event.logicalKey == LogicalKeyboardKey.keyV && !HardwareKeyboard.instance.isShiftPressed) {
        _paste();
        return KeyEventResult.handled;
      }
      // Tab takes Claude Code's suggestion into an empty input, as in
      // Claude Code.
      if (event.logicalKey == LogicalKeyboardKey.tab &&
          _input.text.isEmpty &&
          _suggestion != null &&
          !HardwareKeyboard.instance.isShiftPressed &&
          !HardwareKeyboard.instance.isControlPressed &&
          !HardwareKeyboard.instance.isMetaPressed &&
          !HardwareKeyboard.instance.isAltPressed) {
        _takeSuggestion();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.escape && ctl.busy) {
        guard(context, ctl.interrupt);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 300) ctl.loadOlder();
    });
    if (isDesktop) WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void didUpdateWidget(SessionView old) {
    super.didUpdateWidget(old);
    if (widget.focusRequest != old.focusRequest && widget.focusRequest != 0 && !_termView) _focus.requestFocus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _input.dispose();
    _focus.dispose();
    _slashScroll.dispose();
    _scroll.dispose();
    _chips.dispose();
    super.dispose();
  }

  /// Text from the input method can still be on its way when Enter
  /// arrives; send once the field has stopped changing, or the last
  /// characters are lost.
  void _sendWhenSettled([int waited = 0]) {
    if (_uploading) return;
    final before = _input.text;
    Timer(const Duration(milliseconds: 40), () {
      if (!mounted) return;
      if (_input.text != before && waited < 240) return _sendWhenSettled(waited + 40);
      _send();
    });
  }

  Future<void> _send([String? text]) async {
    final t = (text ?? _input.text).trimRight();
    // Wait for the uploads so their attachments go with the message.
    if ((t.isEmpty && _attachments.isEmpty) || _sending || _uploading) return;
    // The message has left the input: what is typed from now on is the
    // next one, not more of this one.
    final typed = text == null;
    setState(() {
      _sending = true;
      if (typed) _input.clear();
    });
    final sent = [..._attachments];
    if (t.isEmpty && sent.isEmpty) {
      setState(() => _sending = false);
      return;
    }
    final ok = await guard(context, () async {
      await ctl.send(_expandPastes(t), attachments: [for (final a in sent) a.$1]);
      return true;
    });
    if (typed && ok != true) _restore(t);
    if (ok == true && typed) _held.removeWhere((token, _) => t.contains(token));
    if (!mounted) return;
    if (ok == true) _maybeShowTerminal(t);
    setState(() {
      _sending = false;
      if (ok == true && typed) ctl.removeAttachments(sent);
    });
  }

  /// A message that did not go back in the input, before anything typed
  /// since; into the draft when the view has already closed.
  void _restore(String t) {
    if (t.isEmpty) return;
    String join(String rest) => rest.isEmpty ? t : '$t\n$rest';
    if (!mounted) {
      _drafts[widget.sessionId] = join(_drafts[widget.sessionId] ?? '');
      return;
    }
    final all = join(_input.text);
    _input.value = TextEditingValue(
      text: all,
      selection: TextSelection.collapsed(offset: all.length),
    );
  }

  /// The prompt Claude Code suggests next, while Claude is idle.
  String? get _suggestion {
    final info = ctl.info ?? widget.conn.sessions[widget.sessionId];
    return info?.state == SessionState.idle ? info?.suggestion : null;
  }

  void _takeSuggestion() {
    final s = _suggestion;
    if (s == null) return;
    _input.value = TextEditingValue(
      text: s,
      selection: TextSelection.collapsed(offset: s.length),
    );
    _focus.requestFocus();
  }

  /// Takes the session back to before [prompt], as Esc Esc does in Claude
  /// Code; the prompt comes back to the input to change and send again.
  Future<void> _rewind(TimelineEvent prompt) async {
    final p = Palette.of(context);
    // Codex and pi take back only the conversation; files stay as they are.
    final agent = ctl.info?.agent;
    final chatOnly = agent == 'codex' || agent == 'pi';
    final restore = await showAppDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('이 메시지 전으로 되돌릴까요?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: p.panel2, borderRadius: BorderRadius.circular(8)),
                child: Text(prompt.text, maxLines: 4, overflow: TextOverflow.ellipsis),
              ),
              const SizedBox(height: 12),
              const Text('대화를 되돌리면 이 메시지와 그 뒤의 대화가 사라지고, 이 메시지는 입력창으로 돌아옵니다.'),
              const SizedBox(height: 6),
              Text(
                chatOnly
                    ? '${agent == 'pi' ? 'pi는' : 'Codex는'} 대화만 되돌립니다. 그 사이 바뀐 파일은 그대로입니다.'
                    : '코드 되돌리기는 이 메시지 이후 파일 편집 도구가 바꾼 파일에 적용됩니다. Bash로 바꾼 파일에는 적용되지 않으며, 같은 파일에 직접 고친 내용도 덮어쓸 수 있습니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
          if (chatOnly)
            FilledButton(
              autofocus: true, // Enter presses it
              onPressed: () => Navigator.pop(context, 'Restore conversation'),
              child: const Text('대화 되돌리기'),
            )
          else ...[
            TextButton(onPressed: () => Navigator.pop(context, 'Restore code'), child: const Text('코드만')),
            OutlinedButton(onPressed: () => Navigator.pop(context, 'Restore conversation'), child: const Text('대화만')),
            FilledButton(
              autofocus: true, // Enter presses it
              onPressed: () => Navigator.pop(context, 'Restore code and conversation'),
              child: const Text('대화와 코드'),
            ),
          ],
        ],
      ),
    );
    if (restore == null || !mounted) return;
    final text = await guard(context, () => ctl.rewind(prompt.uuid!, restore));
    if (text == null || !mounted) return;
    if (restore == 'Restore code') {
      showToast(context, '코드를 그 메시지 전으로 되돌렸습니다');
      return;
    }
    // The prompt back in the input, before anything typed meanwhile.
    var body = splitAttachments(text).$1.trimRight();
    if (_isBig(body)) body = _holdPaste(body);
    final rest = _input.text;
    final all = rest.trim().isEmpty ? body : '$body\n$rest';
    _input.value = TextEditingValue(
      text: all,
      selection: TextSelection.collapsed(offset: all.length),
    );
    _focus.requestFocus();
  }

  Future<void> _attach(BuildContext anchor) async {
    final info = ctl.info;
    final files = await guard(
      context,
      () => pickUploads(
        anchor,
        browseProject: info == null || info.cwd.isEmpty || widget.conn.isGuest ? null : () => _browseProject(info),
      ),
    );
    if (files == null || files.isEmpty || !mounted) return;
    await _upload(files);
  }

  Future<void> _browseProject(SessionInfo info) async {
    if (!mounted || widget.sessionId != info.id) return;
    final paths = await showPanel<List<String>>(
      context,
      FilesScreen(
        conn: widget.conn,
        root: info.cwd,
        title: widget.conn.projectById(info.projectId)?.name ?? '프로젝트 파일',
        pickFiles: true,
        searchProject: ctl.completeFiles,
      ),
    );
    if (!mounted || paths == null || paths.isEmpty || widget.sessionId != info.id) return;
    _insertPaths(paths);
  }

  Future<void> _upload(List<UploadSource> files) async {
    final errors = await ctl.addUploads(
      files,
      imagesAsWebp: AppScope.maybeOf(context)?.uploadImagesAsWebp ?? false,
    );
    if (errors.isNotEmpty && mounted) await showError(context, errors.first);
  }

  /// Types [paths] into the message at the cursor, as "@" mentions.
  void _insertPaths(List<String> paths) {
    final v = _input.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final before = v.text.substring(0, sel.start);
    final needsQuotes = RegExp(r'[\s"]');
    final text = [for (final p in paths) '@${needsQuotes.hasMatch(p) ? jsonEncode(p) : p}'].join(' ');
    final insert = '${before.isEmpty || before.endsWith(' ') || before.endsWith('\n') ? '' : ' '}$text ';
    _input.value = v
        .replaced(sel, insert)
        .copyWith(
          selection: TextSelection.collapsed(offset: sel.start + insert.length),
          composing: TextRange.empty,
        );
    _slashDismissed = _input.text;
    _focus.requestFocus();
  }

  /// Pastes copied files and images as attachments, and text as text.
  Future<void> _paste() async {
    var files = const <String>[];
    Uint8List? image;
    try {
      // A link copied from a browser comes back among the "files" too (an
      // NSURL on macOS): only files on this computer go up, the rest pastes
      // as text.
      files = [
        for (final f in await Pasteboard.files())
          if (_localFile(f) case final path?) path,
      ];
    } catch (_) {
      // Not every platform has these; text still pastes.
    }
    if (files.isEmpty) {
      try {
        image = await Pasteboard.image;
      } catch (_) {
        // Fall back to text when image clipboard access is unavailable.
      }
    }
    if (!mounted) return;
    if (files.isNotEmpty) {
      await _upload([for (final f in files) UploadSource.file(f)]);
      return;
    }
    if (image != null) {
      final n = DateTime.now();
      final stamp = [n.hour, n.minute, n.second].map((v) => '$v'.padLeft(2, '0')).join();
      await _upload([UploadSource.bytes('pasted-$stamp.png', image)]);
      return;
    }
    var text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.isEmpty || !mounted) return;
    if (_isBig(text)) text = _holdPaste(text);
    final v = _input.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    _input.value = v
        .replaced(sel, text)
        .copyWith(
          selection: TextSelection.collapsed(offset: sel.start + text.length),
          composing: TextRange.empty,
        );
  }

  /// [f] as a path to an existing file on this computer, or null (a web
  /// link, or nothing there).
  static String? _localFile(String f) {
    var path = f;
    final uri = Uri.tryParse(f);
    if (uri != null && uri.hasScheme && uri.scheme.length > 1) {
      if (uri.scheme != 'file') return null;
      path = uri.toFilePath();
    }
    try {
      return File(path).existsSync() || Directory(path).existsSync() ? path : null;
    } catch (_) {
      return null;
    }
  }

  /// The "/" button: starts a command in an empty composer.
  void _slash() {
    if (_input.text.isEmpty) _input.text = '/';
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    _slashDismissed = null;
    _focus.requestFocus();
    _updateSlash();
  }

  static final _slashQuery = RegExp(r'^/(\S*)$');
  static final _mentionQuery = RegExp(r'(^|\s)([@$])(\S*)$');
  static final _mentionSuffix = RegExp(r'\S*');

  /// Shows, filters or hides the suggestions for what is typed.
  void _updateSlash() {
    // Esc closes the list for what is typed; once that text is gone (the
    // input emptied, or typed past), a / opens it again. Kept, a / typed
    // after an Esc'd one showed nothing.
    final dismissed = _slashDismissed;
    if (dismissed != null && !_input.text.startsWith(dismissed)) _slashDismissed = null;
    if (_updateMention()) return;
    _mention = null;
    final m = _slashQuery.firstMatch(_input.text);
    if (m == null || !_focus.hasFocus || _slashDismissed == _input.text) {
      _hideSlash();
      return;
    }
    // Fetched again for another agent (a new session's picker) or model.
    final key = ctl.commandsKey;
    if (_commands.isEmpty || _commandsFor != key) {
      ctl.commands().then((c) {
        if (!mounted) return;
        _commandsFor = key;
        final had = _commands.isNotEmpty;
        _commands = c;
        if (c.isNotEmpty) {
          _updateSlash();
        } else if (had) {
          _hideSlash();
        }
      }, onError: (_) {});
      if (_commands.isEmpty) return;
    }
    final q = m.group(1)!.toLowerCase();
    final starts = <SlashCommand>[], contains = <SlashCommand>[], described = <SlashCommand>[];
    for (final c in _commands) {
      final n = c.name.toLowerCase();
      // Plugin skills and commands match by their own name too:
      // "ux" finds design:ux-copy.
      if (n.startsWith(q) || n.substring(n.indexOf(':') + 1).startsWith(q)) {
        starts.add(c);
      } else if (n.contains(q)) {
        contains.add(c);
      } else if (q.length > 1 && c.description.toLowerCase().contains(q)) {
        described.add(c);
      }
    }
    final matches = [...starts, ...contains, ...described];
    // Typed out in full with nothing more to pick: get out of the way.
    if (matches.isEmpty || (matches.length == 1 && matches.first.name.toLowerCase() == q)) {
      _hideSlash();
      return;
    }
    setState(() {
      _matches = matches;
      _slashIndex = 0;
      if (!_slashPortal.isShowing) _slashPortal.show();
    });
    if (_slashScroll.hasClients) _slashScroll.jumpTo(0);
  }

  /// Takes the list away, rebuilding so it goes this frame.
  void _hideSlash() {
    if (_slashPortal.isShowing) setState(_slashPortal.hide);
  }

  /// Suggests a file or Codex skill for the token just before the cursor.
  bool _updateMention() {
    final asked = ++_mentionAsked;
    final v = _input.value;
    final end = v.selection.isCollapsed ? v.selection.baseOffset : -1;
    final from = max(0, end - 256);
    var m = end < 0 || end > v.text.length ? null : _mentionQuery.firstMatch(v.text.substring(from, end));
    if (m != null && from > 0 && m.start == 0 && m.group(1)!.isEmpty && v.text[from - 1].trim().isNotEmpty) m = null;
    if (m == null || !_focus.hasFocus || _slashDismissed == v.text) return false;
    final prefix = m.group(2)!;
    final skills = prefix == r'$';
    if (skills && ctl.info?.agent != 'codex') return false;
    final query = m.group(3)!;
    final tokenEnd = _mentionSuffix.matchAsPrefix(v.text, end)!.end;
    final range = (end - query.length - 1, tokenEnd, prefix);
    if (_mention != range) _hideSlash();
    final lookup = skills
        ? ctl.skills().then((all) {
            final q = query.toLowerCase();
            return [
              for (final s in all)
                if (s.name.toLowerCase().startsWith(q)) s,
              for (final s in all)
                if (!s.name.toLowerCase().startsWith(q) && s.name.toLowerCase().contains(q)) s,
            ];
          })
        : ctl.completeFiles(query).then((paths) => [for (final p in paths) SlashCommand(p, '')]);
    lookup.then((matches) {
      if (!mounted || asked != _mentionAsked || _slashDismissed == _input.text) return;
      if (skills && ctl.info?.agent != 'codex') return;
      if (matches.isEmpty || (matches.length == 1 && matches.first.name == query)) {
        _hideSlash();
        return;
      }
      setState(() {
        _mention = range;
        _matches = matches;
        _slashIndex = 0;
      });
      if (_slashScroll.hasClients) _slashScroll.jumpTo(0);
      if (!_slashPortal.isShowing) _slashPortal.show();
    }, onError: (_) {
      if (mounted && asked == _mentionAsked) _hideSlash();
    });
    return true;
  }

  /// Inserts the selected mention at the cursor without sending the draft.
  void _pickMention(String name) {
    final mention = _mention;
    if (mention == null) return;
    final v = _input.value;
    final (start, end, prefix) = mention;
    if (end > v.text.length) return;
    final folder = prefix == '@' && name.endsWith('/');
    final suffix = !folder && (end == v.text.length || v.text[end].trim().isNotEmpty) ? ' ' : '';
    final replacement = '$prefix$name$suffix';
    _input.value = TextEditingValue(
      text: v.text.replaceRange(start, end, replacement),
      selection: TextSelection.collapsed(offset: start + replacement.length),
    );
    if (!folder) _slashPortal.hide();
    _focus.requestFocus();
  }

  KeyEventResult? _slashKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return null;
    final key = event.logicalKey;
    void move(int by) {
      setState(() => _slashIndex = (_slashIndex + by) % _matches.length);
      _revealSlash();
    }

    if (key == LogicalKeyboardKey.arrowDown) {
      move(1);
    } else if (key == LogicalKeyboardKey.arrowUp) {
      move(_matches.length - 1);
    } else if (event is KeyRepeatEvent) {
      return null;
    } else if (_mention != null && (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter)) {
      _pickMention(_matches[_slashIndex].name);
    } else if (key == LogicalKeyboardKey.tab) {
      _pickSlash(_matches[_slashIndex], run: false);
    } else if (key == LogicalKeyboardKey.enter && !HardwareKeyboard.instance.isShiftPressed) {
      _pickSlash(_matches[_slashIndex], run: true);
    } else if (key == LogicalKeyboardKey.escape) {
      _slashDismissed = _input.text;
      _slashPortal.hide();
    } else {
      return null;
    }
    return KeyEventResult.handled;
  }

  /// Scrolls the list so the selected row shows whole, with the list's
  /// padding past it at either end.
  void _revealSlash() {
    if (!_slashScroll.hasClients) return;
    const pad = _SlashList.listPad;
    final row = _SlashList.rowExtent(files: _suggestingFiles, width: _slashWidth);
    final top = pad + _slashIndex * row;
    final pos = _slashScroll.position;
    if (top - pad < pos.pixels) {
      _slashScroll.jumpTo(top - pad);
    } else if (top + row + pad > pos.pixels + pos.viewportDimension) {
      _slashScroll.jumpTo((top + row + pad - pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
    }
  }

  /// How wide the list is, as last laid out: its rows take two lines
  /// when narrow.
  double _slashWidth = double.infinity;

  /// Completes the input to a command, or sends it when [run] and it
  /// needs no arguments.
  void _pickSlash(SlashCommand c, {required bool run}) {
    _slashPortal.hide();
    if (run && !c.needsArgs) {
      _input.text = '/${c.name}';
      _send();
      return;
    }
    _input.text = '/${c.name} ';
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    _slashDismissed = _input.text;
    _focus.requestFocus();
  }

  /// The space above the input, below the screen's top (and its notch), for
  /// the command list; on a phone with the keyboard up it is little.
  double _roomAbove(BuildContext context) {
    final box = _composerKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return double.infinity;
    // From the top of the app's overlay: on Android the app starts below
    // the status bar (SystemBars), and there the padding reads 0.
    final root = Overlay.maybeOf(context)?.context.findRenderObject();
    return box.localToGlobal(Offset.zero, ancestor: root).dy - MediaQuery.paddingOf(context).top - 12;
  }

  final _composerKey = GlobalKey();

  /// Hangs the suggestions above [composer], as wide as it. With less room
  /// there than one row (a landscape phone with the keyboard up), it comes
  /// down over the input's top as far as that row needs, never past the
  /// screen's top.
  Widget _withSlashList(Widget composer) => LayoutBuilder(
    builder: (context, box) {
      _slashWidth = box.maxWidth;
      return OverlayPortal(
        controller: _slashPortal,
        overlayChildBuilder: (context) {
          final room = _roomAbove(context);
          final least = _SlashList.leastHeight(files: _suggestingFiles, width: box.maxWidth);
          final down = room.isFinite ? max(0.0, least - room) : 0.0;
          return Positioned(
            left: 0,
            top: 0,
            child: CompositedTransformFollower(
              link: _slashLink,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: Offset(0, down - 6),
              child: TextFieldTapRegion(
                child: SizedBox(
                  width: box.maxWidth,
                  child: _SlashList(
                    files: _suggestingFiles,
                    skills: _suggestingSkills,
                    commands: _matches,
                    busy: ctl.info?.state == SessionState.working,
                    selected: _slashIndex.clamp(0, _matches.length - 1),
                    controller: _slashScroll,
                    onHover: (i) => setState(() => _slashIndex = i),
                    onPick: (c) => _mention != null ? _pickMention(c.name) : _pickSlash(c, run: true),
                    room: room + down,
                  ),
                ),
              ),
            ),
          );
        },
        child: CompositedTransformTarget(
          link: _slashLink,
          child: KeyedSubtree(key: _composerKey, child: composer),
        ),
      );
    },
  );

  /// Commands that answer in the TUI open the terminal next to the chat.
  void _maybeShowTerminal(String sent) {
    if (!sent.startsWith('/') || _termView) return;
    final name = sent.substring(1).split(RegExp(r'\s')).first;
    if (_commands.any((c) => c.name == name && c.terminal)) _showClaudeScreen();
  }

  Future<void> _setMode(String mode) async {
    if (mode == PermissionMode.bypass) {
      final ok = await confirmAction(
        context,
        title: '권한 건너뛰기를 켤까요?',
        body: '${josa(_agentShort, '이', '가')} 모든 도구를 묻지 않고 실행합니다. 이 서버의 파일을 지우거나 명령을 마음대로 실행할 수 있으니, 격리된 환경에서만 쓰세요.',
        confirm: '켜기',
        destructive: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _switchingMode = true);
    final ok = await guard(context, () async {
      await ctl.setMode(mode);
      return true;
    });
    if (mounted) setState(() => _switchingMode = false);
    // Claude Code, Codex (with its /permissions, which can take a few
    // seconds) and pi (sailboat's extension asks by the mode) switch at once;
    // the others take their mode as flags when they start.
    final info = ctl.info;
    if (ok == true && mounted && info != null && !info.claude && !const {'codex', 'pi'}.contains(info.agent) && ctl.running) {
      showToast(
        context,
        mode == PermissionMode.bypass
            ? '승인 요청은 지금부터 자동으로 허용하고, 다음 실행부터는 승인 없이 시작합니다'
            : '다음에 ${josa(_agentShort, '을', '를')} 실행할 때부터 적용됩니다',
      );
    }
  }

  Future<void> _menu(String v) async {
    final info = ctl.info;
    switch (v) {
      case 'model':
        if (info != null) await _pickModel(info);
      case 'account':
        if (info != null) await _pickAccount(info);
      case 'files':
        final info = ctl.info;
        if (info == null) return;
        await showPanel<void>(
          context,
          FilesScreen(
            conn: widget.conn,
            root: info.cwd,
            title: widget.conn.projectById(info.projectId)?.name ?? '임시 세션',
          ),
          width: 760,
          height: 640,
        );
      case 'goal':
        showGoal(context, ctl);
      case 'ports':
        showPorts(context, widget.conn, cwd: info?.cwd);
      case 'agents':
        showAgents(context, ctl);
      case 'workflows':
        showWorkflows(context, ctl);
      case 'tasks':
        showTasks(context, ctl);
      case 'header':
        final app = AppScope.maybeOf(context);
        app?.setCompactHeader(!app.compactHeader);
      case 'terminal':
        await _openShell();
      case 'rename':
        final t = await promptText(context, title: '세션 이름 바꾸기', initial: info?.title);
        if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
      case 'stop':
        await guard(context, ctl.kill);
      case 'resume':
        await guard(context, ctl.resume);
      case 'convert':
        if (info != null) await _convert(info);
      case 'share':
        if (info == null) return;
        await showShareDialog(context, widget.conn, targetId: info.id, project: false, title: info.title);
      case 'promote':
        final name = await promptText(
          context,
          title: '프로젝트로 남기기',
          label: '프로젝트 이름',
          hint: '폴더를 서버의 프로젝트 폴더로 옮깁니다',
          confirm: '남기기',
        );
        if (name == null || name.isEmpty || !mounted) return;
        await guard(context, () async {
          if (ctl.running) await ctl.kill();
          await ctl.promote(name);
        });
      case 'doNotDisturb':
        if (info != null) {
          await editMute(context, name: info.title, until: info.muteUntil,
            set: (minutes) => widget.conn.setMute('session', minutes, id: info.id));
        }
      case 'archive':
        await guard(context, () => ctl.archive(!(info?.archived ?? false)));
      case 'delete':
        final ok = await confirmAction(
          context,
          title: '이 세션을 삭제할까요?',
          body: info?.scratch ?? false
              ? '임시 폴더와 그 안의 파일도 함께 삭제됩니다. 다른 세션과 함께 쓰는 폴더는 남습니다.'
              : info?.worktree != null
              ? 'worktree 폴더를 정리합니다. 브랜치 ${info!.branch}는 남겨 둡니다.'
              : 'Halyard에서 사라집니다. 프로젝트에 남은 $_agentLong 기록은 그대로입니다.',
          confirm: '삭제',
          destructive: true,
        );
        if (!ok || !mounted) return;
        final done = await guard(context, () async {
          await ctl.delete();
          return true;
        });
        if (done == true && mounted && !widget.embedded) Navigator.pop(context);
    }
  }

  Future<void> _convert(SessionInfo info) async {
    final agent = await showConvertDialog(context, convertTargets(widget.conn.agents, info.agent));
    if (agent == null || !mounted) return;
    SessionInfo? made;
    await guard(context, () async => made = await widget.conn.convertSession(info.id, agent));
    final id = made?.id;
    if (id == null || !mounted) return;
    final open = widget.onOpenSession;
    if (open != null) return open(id);
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => SessionScreen(conn: widget.conn, sessionId: id)));
  }

  void _allowFirst() {
    if (!widget.conn.fullAccess(ctl.info)) return;
    final r = ctl.pending.where((r) => r.kind == 'tool').firstOrNull;
    if (r != null) guard(context, () => ctl.respond(r, behavior: 'allow'));
  }

  @override
  Widget build(BuildContext context) {
    // Counted as on screen while it shows, so its alerts do not also pop
    // up as notifications.
    return OnScreenSession(
      serverId: widget.conn.profile.serverId,
      sessionId: widget.sessionId,
      child: CallbackShortcuts(
        bindings: {SingleActivator(LogicalKeyboardKey.enter, meta: isMac, control: !isMac): _allowFirst},
        child: ListenableBuilder(
          listenable: Listenable.merge([ctl, widget.conn]),
          builder: (context, _) {
            final p = Palette.of(context);
            final info = ctl.info ?? widget.conn.sessions[widget.sessionId];
            if (ctl.removed) {
              return const Scaffold(
                body: EmptyState(icon: Icons.delete_outline, title: '삭제된 세션입니다'),
              );
            }
            final compact = MediaQuery.sizeOf(context).width < 600;
            final term = _termView;
            final items = term
                ? const <TimelineItem>[]
                : withStreaming(
                    _timelineItems(info),
                    ctl.events.lastOrNull?.seq ?? 0,
                    info?.streaming,
                    cut: info?.streamingCut ?? false,
                    repairTables: info?.claude == true || info?.agent == 'codex',
                  );
            return Scaffold(
              backgroundColor: p.bg,
              appBar: widget.embedded ? null : belowTitleBar(_phoneBar(context, info)),
              body: LayoutBuilder(
                builder: (context, view) => Column(
                  children: [
                    if (widget.embedded) RepaintBoundary(child: _header(context, info)),
                    if (term)
                      Expanded(child: _terminalView(context, info, compact))
                    else
                      Expanded(
                        child: FileDropZone(
                          label: '놓으면 메시지에 첨부합니다',
                          onFiles: _upload,
                          // This Mac's own sailboat reads the folder where it is.
                          onFolders: widget.conn.profile.local ? _insertPaths : null,
                          child: AttachmentScope(
                            load: ctl.download,
                            read: ctl.readPath,
                            child: PortScope(
                              conn: widget.conn,
                              workingDirectory: info?.cwd,
                              sessionId: ctl.id,
                              child: ChatActions(
                                // Claude Code's rewind, Codex's and pi's; other agents have none sailboat drives.
                                onRewind:
                                    info != null &&
                                        info.running &&
                                        info.state == SessionState.idle &&
                                        (info.claude || info.agent == 'codex' || info.agent == 'pi')
                                    ? _rewind
                                    : null,
                                onSendNow: info?.state == SessionState.working && info?.claude == true
                                    ? () async => guard(context, ctl.sendNow)
                                    : null,
                                onDropQueued: info?.state == SessionState.working && info?.claude == true
                                    ? (text) async => guard(context, () => ctl.dropQueued(text))
                                    : null,
                                agents: info?.agents ?? const [],
                                onOpenAgent: (a) => showAgent(context, ctl, a),
                                workflows: info?.workflows ?? const [],
                                onOpenWorkflow: (r) => showWorkflow(context, ctl, r.id),
                                child: _conversation(context, items, info, compact),
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (widget.shellOpen && info != null) ...[
                      PaneResizer(
                        axis: Axis.vertical,
                        onDrag: (dy) => setState(
                          () => _terminalHeight = (_terminalHeight - dy).clamp(120.0, _shellMost(view.maxHeight)),
                        ),
                        onEnd: () {},
                        onReset: () => setState(() => _terminalHeight = 320),
                      ),
                      SizedBox(
                        height: _terminalHeight.clamp(120.0, _shellMost(view.maxHeight)),
                        child: _SessionShell(
                          key: ValueKey('shell-${widget.sessionId}'),
                          conn: widget.conn,
                          sessionId: widget.sessionId,
                          cwd: info.cwd,
                          onClose: widget.onCloseShell,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// How tall the shell panel may be in a view [height] tall: half of it,
  /// and never so much that the header, the conversation and its input
  /// lose the 300 or so they need in a small window.
  static double _shellMost(double height) => max(120.0, min(height * 0.5, height - 300));

  /// The whole session as Claude Code's own screen. Permission requests
  /// still come through the app's hooks, so their cards stay above it.
  Widget _terminalView(BuildContext context, SessionInfo? info, bool compact) {
    final running = info?.running ?? false;
    final fresh = info?.fresh ?? false;
    // The cards share the view with the terminal, which keeps a good part
    // of it: its rows (and the server's PTY) never shrink to nothing.
    return LayoutBuilder(
      builder: (context, box) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (ctl.pending.isNotEmpty) ...[
            _pendingCards(compact, _pendingRoom(box.maxHeight - 8, keep: _terminalKeep(box.maxHeight))),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: running
                ? TerminalPanel(
                    key: ValueKey('fullterm-${widget.sessionId}'),
                    ctl: ctl,
                    subtitle: '$_agentLong 화면을 그대로 조작합니다',
                    focusRequest: widget.focusRequest,
                  )
                : EmptyState(
                    icon: Icons.terminal,
                    title: fresh
                        ? '터미널에서 ${josa(_agentLong, '을', '를')} 시작합니다'
                        : '${josa(_agentLong, '이', '가')} 멈춰 있습니다',
                    body: ctl.error,
                    action: AsyncActionButton(
                      action: () => guard(context, ctl.resume),
                      builder: (onPressed, loading) => FilledButton.icon(
                        onPressed: onPressed,
                        icon: loading ? Semantics(label: '처리 중', child: const Spinner(size: 16)) : const Icon(Icons.play_arrow, size: 16),
                        label: Text(fresh ? '시작' : '재개'),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// What the terminal keeps of [room] while cards are up.
  static double _terminalKeep(double room) => max(room * 0.45, min(160, room * 0.6));

  /// What the timeline keeps of [room] (the height it and the cards share
  /// once the input has its own) while cards are up: a few rows of it, and
  /// less as room runs short (the keyboard up), where the request the
  /// agent waits on comes first.
  static double _timelineKeep(double room) => (room * 0.3 - 60).clamp(min(48, room * 0.2), 240);

  /// How tall the pending cards may be in [room], of which the view beside
  /// them keeps [keep]: some 60% of it, or 400px where that leaves a card
  /// too little for its buttons (a short screen, the keyboard up).
  static double _pendingRoom(double room, {required double keep}) => max(0, min(room - keep, max(room * 0.6, 400)));

  /// The requests waiting on the user, in one region at most [maxHeight] tall.
  Widget _pendingCards(bool compact, double maxHeight) =>
      _PendingCards(key: const ValueKey('pending'), ctl: ctl, compact: compact, maxHeight: maxHeight);

  // The chat's items, built again only when what they come from changed:
  // the session pushes many updates (its status, other sessions) that
  // leave the conversation as it was.
  Object? _itemsKey;
  List<TimelineItem> _items = const [];

  int? _goalRevision;
  Goal? _goal;

  Goal? get _latestGoal {
    if (_goalRevision != ctl.revision) {
      _goal = Goal.latest(ctl.goalEvents);
      _goalRevision = ctl.revision;
    }
    return _goal;
  }

  List<TimelineItem> _timelineItems(SessionInfo? info) {
    final interrupts = info?.interrupts ?? const <int>{};
    final codexQueue = info?.codexQueue ?? const <String>[];
    final codexHeld = info?.codexHeld ?? const <String>[];
    final key = Object.hash(
      ctl.revision,
      info?.running ?? false,
      info?.shell,
      info?.shellOutput,
      Object.hashAllUnordered(interrupts),
      Object.hashAll(codexQueue),
      Object.hashAll(codexHeld),
    );
    if (key != _itemsKey) {
      _itemsKey = key;
      _items = buildItems(
        ctl.events,
        ctl.results,
        btws: ctl.btws,
        running: info?.running ?? false,
        shell: info?.shell,
        shellOutput: info?.shellOutput,
        interrupts: interrupts,
        codexQueue: codexQueue,
        codexHeld: codexHeld,
      );
    }
    return _items;
  }

  /// What the timeline keeps of [room] (the conversation's height) from
  /// the input, however much is typed or attached.
  static double _inputKeep(double room) => isDesktop ? min(120, room * 0.35) : min(60, room * 0.15);

  Widget _conversation(BuildContext context, List<TimelineItem> items, SessionInfo? info, bool compact) {
    // The height the conversation really has: below the header, above the
    // keyboard and the shell panel.
    return LayoutBuilder(builder: (context, outer) => _conversationIn(context, items, info, compact, outer.maxHeight));
  }

  Widget _conversationIn(BuildContext context, List<TimelineItem> items, SessionInfo? info, bool compact, double room) {
    final inputMax = room.isFinite ? max(0.0, room - _inputKeep(room)) : double.infinity;
    return Column(
      children: [
        // The chat scrolls in a layer of its own (its scrollbar too), the
        // input and the bar that moves while Claude works in theirs.
        // The pending cards share what the input leaves with the timeline,
        // which keeps a few rows: laid out after the input, they can never
        // push it off the screen.
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: RepaintBoundary(child: _timeline(context, items, info, compact))),
                if (info?.state == SessionState.working)
                  if (MediaQuery.disableAnimationsOf(context))
                    SizedBox(height: 2, child: ColoredBox(color: Palette.of(context).accent))
                  else
                    const RepaintBoundary(child: LinearProgressIndicator(minHeight: 2)),
                if (ctl.pending.isNotEmpty)
                  _pendingCards(compact, _pendingRoom(box.maxHeight - 2, keep: _timelineKeep(box.maxHeight))),
              ],
            ),
          ),
        ),
        if (ctl.terminalPrompt)
          Padding(
            padding: EdgeInsets.fromLTRB(compact ? 10 : 24, 8, compact ? 10 : 24, 0),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 860),
                child: TerminalPromptCard(agent: _agentLong, onOpen: _termView ? null : _showClaudeScreen),
              ),
            ),
          ),
        if (info != null && !info.running && !info.fresh && !info.idleStopped)
          _stoppedBar(context, info, compact)
        else ...[
          // Docker mode: its image builds, or its container starts, in its
          // terminal.
          if (info != null && info.preparing != null && info.running)
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 10 : 24, 6, compact ? 10 : 24, 0),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 860),
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: Row(
                      children: [
                        const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.5)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            switch (info.preparing) {
                              'fetch' => '컨테이너에서 쓸 Linux용 실행 파일을 내려받는 중입니다 · 버전마다 한 번만 받습니다',
                              'build' => 'Sailfile로 개발 환경 이미지를 빌드하는 중입니다 · 처음에는 몇 분 걸릴 수 있습니다',
                              _ => '컨테이너를 시작하는 중입니다',
                            },
                            style: TextStyle(fontSize: 12, color: Palette.of(context).muted),
                          ),
                        ),
                        if (!_termView) TextButton(onPressed: _showClaudeScreen, child: const Text('진행 상황 보기')),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // Stopped for sitting idle: the input stays; a message restarts it.
          if (info != null && info.idleStopped && !info.running)
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 10 : 24, 6, compact ? 10 : 24, 0),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 860),
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: Row(
                      children: [
                        Icon(Icons.bedtime_outlined, size: 14, color: Palette.of(context).muted),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '쉬고 있어 ${josa(_agentShort, '을', '를')} 껐습니다 · 메시지를 보내면 이어서 다시 켭니다',
                            style: TextStyle(fontSize: 12, color: Palette.of(context).muted),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          // Keyed: the progress bar coming and going above it took its
          // place, and the input was built anew, leaving the / list's
          // portal controller detached (no list while Claude worked).
          // At most what the timeline leaves: sized to fit it, and past
          // that (a short landscape screen) its top scrolls away, never the
          // input and Send at its bottom.
          RepaintBoundary(
            key: const ValueKey('composer'),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: inputMax),
              child: SingleChildScrollView(
                primary: false,
                reverse: true,
                child: widget.conn.canChat(info)
                    ? _composer(context, info, compact, room: room, most: inputMax)
                    : const _ViewOnlyBar(),
              ),
            ),
          ),
        ],
      ],
    );
  }

  PreferredSizeWidget _phoneBar(BuildContext context, SessionInfo? info) {
    final p = Palette.of(context);
    final state = info?.state ?? SessionState.exited;
    return AppBar(
      titleSpacing: 0,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(info?.title ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
          Row(
            children: [
              StatusIcon(state, size: 10, agents: info?.agentsOnly ?? false),
              const SizedBox(width: 6),
              Text(
                StatusIcon.label(state, agents: info?.agentsOnly ?? false),
                style: TextStyle(fontSize: 12, color: p.stateColor(state)),
              ),
              if (info?.bypass ?? false) ...[const SizedBox(width: 8), const BypassMark(size: 11)],
              if (info?.branch != null) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    info!.branch!,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, size: 11, color: p.muted),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
      actions: [
        if (widget.conn.fullAccess(info))
          IconBtn(
            icon: _termView ? Icons.chat_bubble_outline : Icons.terminal,
            tooltip: _termView ? '채팅으로 보기' : '터미널로 보기',
            onPressed: () => _setTermView(!_termView),
          ),
        IconBtn(icon: Icons.info_outline, tooltip: '세션 정보', onPressed: () => _showInspectorSheet(context)),
        if (NoticeScope.maybeOf(context) case final notices?) NotificationCenterButton(notices: notices),
        _moreMenu(info),
      ],
    );
  }

  void _showInspectorSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.7,
        child: Inspector(ctl: ctl),
      ),
    );
  }

  /// The session's menu. [folded]: also what a narrow header has no room
  /// for (the terminal, the header toggle).
  bool _canPickModel(SessionInfo? info) =>
      info != null && (info.claude || info.agent == 'codex' || info.agent == 'pi') && widget.conn.fullAccess(info);

  /// Claude's model lists as last fetched, by account: each offers its own.
  final _claudeModels = <String, List<ModelChoice>>{};

  Future<List<ModelChoice>> _loadClaudeModels(String account) async {
    final result = await widget.conn.call('session.claudeModels', {'id': widget.sessionId});
    final list = [for (final model in result as List) ModelChoice.fromJson(model as Map<String, dynamic>)];
    if (list.isNotEmpty) _claudeModels[account] = list;
    return list;
  }

  /// The model as the header names it: the running CLI's name for it, else
  /// the name in the list it was picked from, else its id.
  String? _modelLabel(SessionInfo? info) {
    final id = info?.model;
    if (info?.modelName case final name?) return name;
    if (id == null || id.isEmpty) return null;
    final list = info!.claude ? _claudeModels[info.account ?? ClaudeAccount.main] ?? const [] : info.models;
    for (final c in list) {
      if (c.id == id) return c.name;
    }
    return id;
  }

  /// Changes the session's account. Its model may not be one the new account
  /// offers: that is said now, rather than by a start that fails.
  Future<void> _pickAccount(SessionInfo info) async {
    await pickSessionAccount(context, widget.conn, info);
    if (!mounted) return;
    final now = widget.conn.sessions[info.id];
    final model = now?.model;
    final account = now?.account ?? ClaudeAccount.main;
    if (now == null || account == (info.account ?? ClaudeAccount.main) || model == null || model.isEmpty) return;
    final List<ModelChoice> list;
    try {
      list = await _loadClaudeModels(account);
    } catch (_) {
      return; // an older server, or no list to check against
    }
    if (!mounted) return;
    setState(() {});
    if (list.isNotEmpty && currentModelIndex(list, model) < 0) {
      showToast(context, '이 계정의 모델 목록에 $model 모델이 없습니다. 모델을 다시 골라 주세요.');
    }
  }

  Future<void> _pickModel(SessionInfo info) async {
    final account = info.account ?? ClaudeAccount.main;
    final fallback = info.claude && info.models.isEmpty
        ? const [
            ModelChoice(id: 'opus', name: 'Opus'),
            ModelChoice(id: 'sonnet', name: 'Sonnet'),
            ModelChoice(id: 'haiku', name: 'Haiku'),
          ]
        : info.models;
    final selected = await showAppDialog<String>(
      context: context,
      builder: (context) => ModelPickerDialog(
        current: info.model ?? '',
        // The list known from before shows at once while a new one comes.
        initial: info.claude ? (_claudeModels[account] ?? fallback) : info.models,
        load: info.claude ? () => _loadClaudeModels(account) : null,
        allowManual: info.claude || info.models.isEmpty && !ctl.running,
        emptyNote: !info.claude && ctl.running
            ? '${info.agent == 'pi' ? 'pi' : 'Codex'} 모델 목록이 없습니다. 터미널에서 /model을 실행하세요.'
            : null,
      ),
    );
    if (!mounted || selected == null) return;
    final model = selected.isEmpty ? await promptText(context, title: '모델 ID 직접 입력', initial: info.model) : selected;
    if (!mounted || model == null || model.trim().isEmpty) return;
    await _setModel(model.trim());
  }

  Future<void> _setModel(String model) async {
    await guard(context, () => widget.conn.call('session.setModel', {'id': widget.sessionId, 'model': model}));
  }

  /// Whether there is another Claude account this session could run on.
  bool _canPickAccount(SessionInfo info) => widget.conn.hasAccounts && info.claude && widget.conn.accounts.showsAccount(info.account);

  Widget _moreMenu(SessionInfo? info, {bool folded = false}) {
    return Builder(
      builder: (bc) => IconBtn(
        icon: Icons.more_horiz,
        tooltip: '더보기',
        onPressed: () async {
          final app = AppScope.maybeOf(context);
          final compactHeader = app?.compactHeader ?? false;
          final guest = widget.conn.isGuest;
          final plugins = info == null ? null : PluginMenu(widget.conn, 'session.contextMenu', {'sessionId': info.id});
          final picked = await showAppMenu<String>(bc, [
            ...?plugins?.items,
            if (_canPickModel(info)) menuItem('model', '모델 변경'),
            // A guest has the conversation, and nothing else of the server.
            if (guest) ...[
              if (folded && app != null) menuItem('header', compactHeader ? '헤더 자세히' : '헤더 간단히'),
              if (_latestGoal != null) menuItem('goal', '목표'),
              if (info?.agents.isNotEmpty ?? false) menuItem('agents', '에이전트'),
              if (info?.workflows.isNotEmpty ?? false) menuItem('workflows', '워크플로'),
              if (!ctl.running && !ctl.fresh && widget.conn.canChat(info)) menuItem('resume', '재개'),
              if (widget.conn.fullAccess(info)) ...[
                if (folded && info != null && widget.conn.connected) menuItem('terminal', '터미널'),
                menuItem('rename', '이름 바꾸기'),
                if (ctl.running) menuItem('stop', '$_agentShort 멈추기'),
              ],
            ] else ...[
            if (folded && info != null && widget.conn.connected) menuItem('terminal', '터미널'),
            if (folded && app != null) menuItem('header', compactHeader ? '헤더 자세히' : '헤더 간단히'),
            menuItem('files', '파일 보기'),
            menuItem('ports', '포트 미리보기'),
            if (_latestGoal != null) menuItem('goal', '목표'),
            if (info?.agents.isNotEmpty ?? false) menuItem('agents', '에이전트'),
            if (info?.workflows.isNotEmpty ?? false) menuItem('workflows', '워크플로'),
            if (info?.tasks.isNotEmpty ?? false) menuItem('tasks', '백그라운드 작업'),
            if (info != null && widget.conn.canShare)
              menuItem('share', '공유…', checked: widget.conn.sharesOf(info.id).isNotEmpty),
            // The owner's alone (session.convert), once there is a conversation.
            if (info != null &&
                !ctl.fresh &&
                !widget.conn.isGuest &&
                convertTargets(widget.conn.agents, info.agent).isNotEmpty)
              menuItem('convert', '다른 에이전트로 이어가기…', enabled: widget.conn.connected),
            if (info != null && _canPickAccount(info))
              menuItem('account', 'Claude 계정…', enabled: widget.conn.connected),
            menuItem('rename', '이름 바꾸기'),
            if (ctl.running) menuItem('stop', '$_agentShort 멈추기') else if (!ctl.fresh) menuItem('resume', '재개'),
            if (info?.scratch ?? false) menuItem('promote', '프로젝트로 남기기…'),
            if (info != null)
              menuItem('doNotDisturb', '방해 금지…', checked: muteActive(info.muteUntil), enabled: widget.conn.connected),
            menuItem('archive', info?.archived ?? false ? '보관 해제' : '보관'),
            const PopupMenuDivider(),
            menuItem('delete', '삭제'),
            ],
          ]);
          if (picked != null && mounted && plugins?.open(context, picked) != true) await _menu(picked);
        },
      ),
    );
  }

  Widget _header(BuildContext context, SessionInfo? info) {
    final p = Palette.of(context);
    final state = info?.state ?? SessionState.exited;
    final goal = _latestGoal;
    final project = widget.conn.projectById(info?.projectId);
    final crumb = [
      project?.name ?? '임시 세션',
      ?info?.branch,
      if (info != null) info.cwd.replaceFirst(widget.conn.info?.home ?? '\u0000', '~'),
    ].join(' · ');
    // Compact: the title alone, on a shorter bar; the folder is its tooltip.
    final app = AppScope.maybeOf(context);
    final compact = app?.compactHeader ?? false;
    final header = Container(
      padding: EdgeInsets.fromLTRB(24, compact ? 5 : 12, 12, compact ? 5 : 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          // A narrow pane: the terminal and the header toggle move to the
          // more menu, the status to its icon.
          final tight = w < 300;
          final hidden = !widget.inspectorShown;
          final model = _modelLabel(info);
          final selectable = _canPickModel(info);
          final pills = <Widget>[
            Tooltip(
              message: w < 360 ? StatusIcon.label(state, agents: info?.agentsOnly ?? false) : '',
              child: w < 360
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: StatusIcon(state, size: 11, agents: info?.agentsOnly ?? false),
                    )
                  : Pill(
                      StatusIcon.label(state, agents: info?.agentsOnly ?? false),
                      color: p.stateColor(state),
                      icon: StatusIcon(state, size: 11, agents: info?.agentsOnly ?? false),
                    ),
            ),
            if (info?.bypass ?? false)
              if (w >= 560)
                Pill(
                  'bypass',
                  color: p.onAccent,
                  background: p.red,
                  icon: Icon(Icons.shield, size: 11, color: p.onAccent),
                )
              else
                const BypassMark(),
            if (goal != null && goal.active && hidden)
              Pill(
                '목표',
                color: p.accent,
                icon: Icon(Icons.flag_outlined, size: 11, color: p.accent),
                tooltip: goal.condition,
                onTap: () => showGoal(context, ctl),
              ),
            if (info?.docker ?? false)
              Pill(
                'Docker',
                color: p.muted,
                icon: Icon(Icons.directions_boat_outlined, size: 11, color: p.muted),
                tooltip: '이 세션만의 컨테이너에서 실행합니다 (프로젝트의 Sailfile)',
              ),
            if (info != null && w >= 480 && _canPickAccount(info))
              Pill(
                widget.conn.accounts.nameOf(info.account)!,
                color: p.muted,
                icon: widget.conn.badgeOf(info) == null
                    ? Icon(Icons.person_outline, size: 11, color: p.muted)
                    : AgentIcon('claude', size: 11, badge: widget.conn.badgeOf(info)),
                tooltip: '이 세션의 Claude 계정',
                onTap: () => _pickAccount(info),
              ),
            if ((info?.runningAgents ?? 0) > 0 && hidden)
              Pill(
                '에이전트 ${info!.runningAgents}',
                color: p.accent,
                icon: const AgentsPulse(size: 11),
                tooltip: '실행 중인 에이전트 보기',
                onTap: () => showAgents(context, ctl),
              ),
            if ((info?.runningWorkflows ?? 0) > 0 && hidden)
              Pill(
                '워크플로 ${info!.runningWorkflows}',
                color: p.accent,
                icon: Icon(Icons.account_tree_outlined, size: 11, color: p.accent),
                tooltip: '실행 중인 워크플로 보기',
                onTap: () => info.runningWorkflows == 1
                    ? showWorkflow(context, ctl, info.workflows.firstWhere((w) => w.running).id)
                    : showWorkflows(context, ctl),
              ),
            if ((info?.runningTasks ?? 0) > 0 && hidden)
              Pill(
                '백그라운드 ${info!.runningTasks}',
                color: p.accent,
                icon: Icon(Icons.terminal, size: 11, color: p.accent),
                tooltip: '실행 중인 백그라운드 작업 보기',
                onTap: () => showTasks(context, ctl),
              ),
            // Not started, it has no model to show yet: the pill is how one
            // is picked, however narrow the header.
            if (model != null || (selectable && (w >= 760 || ctl.fresh)))
              Pill(
                model ?? '모델 선택',
                color: p.muted,
                background: p.panel2,
                bold: false,
                icon: selectable ? const Icon(Icons.expand_more, size: 13) : null,
                tooltip: selectable ? '모델 변경' : null,
                onTap: selectable ? () => _pickModel(info!) : null,
              ),
          ];
          final badgesBelow = tight || (pills.length > 1 && (w < 760 || pills.length > 2));
          final badges = Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: pills,
          );
          final title = Tooltip(
            message: compact ? '${info?.title ?? ''}\n$crumb' : info?.title ?? '',
            waitDuration: rowTooltipWait,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  info?.title ?? '',
                  maxLines: !compact && w < 520 ? 2 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: compact ? 14 : 16, fontWeight: FontWeight.w600),
                ),
                if (!compact)
                  Text(
                    crumb,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, color: p.muted),
                  ),
              ],
            ),
          );
          final top = Row(
            children: [
              Expanded(child: title),
              if (!badgesBelow) ...[
                const SizedBox(width: 12),
                ConstrainedBox(constraints: BoxConstraints(maxWidth: w * 0.33), child: badges),
              ],
              const SizedBox(width: 8),
              if (info != null && !info.claude && info.chat) ...[
                Tooltip(
                  message: widget.conn.agentById(info.agent)?.name ?? info.agent!,
                  child: AgentIcon(info.agent, size: 16),
                ),
                const SizedBox(width: 6),
              ],
              if (!widget.conn.fullAccess(info))
                const SizedBox.shrink()
              else if (info == null || info.chat)
                _ViewSwitch(terminal: _termView, onChanged: _setTermView)
              else
                Tooltip(
                  message: '${widget.conn.agentById(info.agent)?.name ?? info.agent} 세션은 터미널로 봅니다',
                  child: Pill(
                    widget.conn.agentById(info.agent)?.name ?? info.agent!,
                    color: p.accent,
                    icon: AgentIcon(info.agent, size: 11),
                  ),
                ),
              const SizedBox(width: 4),
              if (tight || widget.conn.isGuest)
                const SizedBox.shrink()
              else if (w >= 680)
                Tooltip(
                  message: '터미널 ($modKey`)',
                  child: AsyncActionButton(
                    action: info != null && widget.conn.connected ? _openShell : null,
                    builder: (onPressed, loading) => OutlinedButton.icon(
                      onPressed: onPressed,
                      icon: loading ? Semantics(label: '처리 중', child: const Spinner(size: 15)) : const Icon(Icons.terminal, size: 15),
                      label: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [const Text('터미널'), const SizedBox(width: 6), Kbd('$modKey`')],
                      ),
                    ),
                  ),
                )
              else
                AsyncActionButton(
                  action: info != null && widget.conn.connected ? _openShell : null,
                  builder: (onPressed, loading) => IconBtn(
                    icon: Icons.terminal,
                    tooltip: '터미널 ($modKey`)',
                    onPressed: onPressed,
                    loading: loading,
                  ),
                ),
              if (app != null && !tight)
                IconBtn(
                  icon: compact ? Icons.unfold_more : Icons.unfold_less,
                  tooltip: compact ? '헤더 자세히' : '헤더 간단히',
                  onPressed: () => app.setCompactHeader(!compact),
                ),
              _moreMenu(info, folded: tight),
            ],
          );
          if (!badgesBelow) return top;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [top, SizedBox(height: compact ? 4 : 7), badges],
          );
        },
      ),
    );
    return header;
  }

  Widget _timeline(BuildContext context, List<TimelineItem> items, SessionInfo? info, bool compact) {
    if (ctl.loading) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty && (info?.fresh ?? false)) return _freshState(context, info!);
    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.chat_bubble_outline,
        title: info?.state == SessionState.starting
            ? '${josa(_agentLong, '을', '를')} 시작하는 중…'
            : '$_agentShort에게 말을 걸어 보세요',
        body: ctl.error,
      );
    }
    return Stack(
      children: [
        StickyFold(padding: compact ? 12 : 24, child: _list(items, compact)),
        // Scrolled up away from the latest: a button back down to it.
        Positioned(
          right: compact ? 12 : 20,
          bottom: 12,
          child: _ToLatest(controller: _scroll),
        ),
      ],
    );
  }

  Widget _list(List<TimelineItem> items, bool compact) => TimelineList(
    items: items,
    controller: _scroll,
    padding: EdgeInsets.fromLTRB(compact ? 8 : 24, compact ? 6 : 12, compact ? 8 : 24, compact ? 8 : 16),
    older: ctl.hasOlder
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: ctl.loadingOlder
                  ? const CircularProgressIndicator()
                  : TextButton(onPressed: ctl.loadOlder, child: const Text('이전 메시지 불러오기')),
            ),
          )
        : null,
  );

  /// A session that has not started: Claude Code starts with the first
  /// message, and the worktree can still be turned on or off.
  Widget _freshState(BuildContext context, SessionInfo info) {
    final p = Palette.of(context);
    final project = widget.conn.projectById(info.projectId);
    final git = project?.git ?? false;
    final model = _modelLabel(info);
    return EmptyState(
      icon: Icons.chat_bubble_outline,
      title: '$_agentShort에게 말을 걸어 보세요',
      body: ctl.error ?? '첫 메시지를 보내면 ${project?.name ?? '임시 폴더'}에서 ${josa(_agentLong, '이', '가')} 시작됩니다.',
      action: !git && !_canPickAccount(info) && !_canPickModel(info)
          ? null
          : Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_canPickAccount(info))
                  AccountChoice(conn: widget.conn, info: info, onPressed: () => _pickAccount(info)),
                if (_canPickModel(info))
                  OutlinedButton.icon(
                    key: const ValueKey('fresh:model'),
                    onPressed: widget.conn.connected ? () => _pickModel(info) : null,
                    icon: const Icon(Icons.memory, size: 16),
                    label: Text('모델: ${model ?? '기본'}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                if (git)
                  // As tall as the buttons beside it.
                  Container(
                    key: const ValueKey('fresh:worktree'),
                    height: controlHeight,
                    padding: const EdgeInsets.only(left: 12, right: 6),
                    decoration: BoxDecoration(
                      color: p.panel,
                      border: Border.all(color: p.border),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.account_tree_outlined, size: 15, color: p.muted),
                        const SizedBox(width: 8),
                        const Text('워크트리에서 작업'),
                        const SizedBox(width: 4),
                        Tooltip(
                          message: '별도 브랜치의 작업 폴더에서 시작합니다',
                          child: Icon(Icons.help_outline, size: 13, color: p.idle),
                        ),
                        const SizedBox(width: 8),
                        // The switch's own 40px would stretch the box.
                        SizedBox(
                          height: controlHeight - 4,
                          child: FittedBox(
                            child: Switch(
                              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              value: info.wantWorktree,
                              onChanged: (v) => guard(context, () => ctl.setWorktree(v)),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    );
  }

  Widget _stoppedBar(BuildContext context, SessionInfo info, bool compact) {
    final p = Palette.of(context);
    // A long error (a panic and its stack) shows its first line here, the
    // rest behind "자세히": the bar keeps its height, and 재개 its place.
    final error = info.exitError?.trim() ?? '';
    final first = error.split('\n').first;
    // Two lines of a phone's bar hold some 40 characters after "종료됐습니다:";
    // a first line longer than that is cut, so it too reads in full there.
    final more = error.length > first.length || first.length > 40;
    return SafeArea(
      top: false,
      child: Container(
        margin: EdgeInsets.fromLTRB(compact ? 6 : 24, compact ? 4 : 10, compact ? 6 : 24, compact ? 6 : 16),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: const BoxConstraints(maxWidth: 860),
        decoration: BoxDecoration(
          color: p.panel,
          border: Border.all(color: p.border),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            StatusIcon(SessionState.exited, size: 14),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                error.isNotEmpty
                    ? '${josa(_agentShort, '이', '가')} 종료됐습니다: $first'
                    : '이 세션에서 ${josa(_agentShort, '이', '가')} 실행 중이 아닙니다.',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (more) ...[
              const SizedBox(width: 6),
              TextButton(
                style: _rowButton(TextButton.styleFrom()),
                onPressed: () => _showExitError(context, error),
                child: const Text('자세히'),
              ),
            ],
            const SizedBox(width: 6),
            AsyncActionButton(
              action: () => guard(context, ctl.resume),
              builder: (onPressed, loading) => FilledButton.icon(
                onPressed: onPressed,
                icon: loading ? Semantics(label: '처리 중', child: const Spinner(size: 16)) : const Icon(Icons.play_arrow, size: 16),
                label: const Text('재개'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The whole of the agent's exit error, to read and copy.
  void _showExitError(BuildContext context, String error) {
    showAppDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${josa(_agentShort, '이', '가')} 종료된 이유'),
        content: SizedBox(
          width: 640,
          child: SingleChildScrollView(child: SelectableText(error, style: mono(context, size: 12))),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: error));
              showToast(context, '오류를 복사했습니다');
            },
            child: const Text('복사'),
          ),
          FilledButton(autofocus: true, onPressed: () => Navigator.pop(context), child: const Text('닫기')),
        ],
      ),
    );
  }

  double get _composerControlHeight => isDesktop ? 26 : 34;

  ButtonStyle _rowButton(ButtonStyle base) => base.merge(
    ButtonStyle(
      fixedSize: WidgetStatePropertyAll(Size.fromHeight(_composerControlHeight)),
      minimumSize: WidgetStatePropertyAll(Size(0, _composerControlHeight)),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
    ),
  );

  Widget _composerIcon(IconData icon, String tooltip, VoidCallback onPressed) =>
      IconBtn(icon: icon, tooltip: tooltip, onPressed: onPressed, boxSize: _composerControlHeight);

  /// A popup button's ink clipped to its 8px box, so its hover and press
  /// show (a PopupMenuButton with a custom child has no Material of its own).
  /// A [fill] goes on the Material, under the ink, not on the child above it.
  Widget _menuInk(Widget child, {Color? fill}) => Material(
    type: fill == null ? MaterialType.transparency : MaterialType.canvas,
    color: fill,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    clipBehavior: Clip.antiAlias,
    child: child,
  );

  /// [compact] (a phone): its icon only, with ✦ while ultracode is on (its
  /// own chip has no room there).
  Widget _effortButton(BuildContext context, SessionInfo? info, {bool compact = false}) {
    final p = Palette.of(context);
    final current = info?.effort ?? 'auto';
    final items = effortItems(info?.efforts);
    final label = effortLabels[current]?.$1 ?? current;
    final claude = info?.claude ?? true;
    final models = info?.models ?? const <ModelChoice>[];
    final enabled = info != null && (ctl.running || ctl.fresh) && widget.conn.fullAccess(info);
    final fast = info?.fastMode == true;
    final iconColor = enabled ? p.muted : p.idle;
    return _menuInk(
      PopupMenuButton<String>(
        popUpAnimationStyle: AnimationStyle.noAnimation,
        tooltip: models.isEmpty ? 'Effort: 모델이 얼마나 깊이 생각할지' : '모델과 effort',
        enabled: enabled,
        onSelected: (e) {
          if (e == 'fast') {
            guard(context, () => ctl.setFast(!fast));
          } else if (e.startsWith('model:')) {
            _setModel(e.substring(6));
          } else {
            _setEffort(e, info);
          }
        },
        offset: const Offset(0, -8),
        position: PopupMenuPosition.over,
        itemBuilder: (context) => [
          // The agent's models, where it lists them (Codex): a phone has no
          // room for the header's model pill.
          // Some providers list hundreds: those are picked from the dialog.
          if (models.isNotEmpty && models.length <= 20) ...[
            const PopupMenuItem(enabled: false, height: 28, child: Text('모델', style: TextStyle(fontSize: 11))),
            for (final m in models)
              PopupMenuItem(
                value: 'model:${m.id}',
                height: menuItemHeight,
                child: Row(
                  children: [
                    m.id == info?.model ? Icon(Icons.check, size: 15, color: p.accent) : const SizedBox(width: 15),
                    const SizedBox(width: 8),
                    Text(m.name),
                    if (m.description.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          m.description,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: p.muted),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            const PopupMenuDivider(),
            const PopupMenuItem(enabled: false, height: 28, child: Text('Effort', style: TextStyle(fontSize: 11))),
          ],
          for (final (id, name, hint) in items)
            PopupMenuItem(
              value: id,
              height: menuItemHeight,
              // Laid out as menuItem() lays out a checkable item.
              child: Row(
                children: [
                  id == current ? Icon(Icons.check, size: 15, color: p.accent) : const SizedBox(width: 15),
                  const SizedBox(width: 8),
                  Text(name),
                  if (hint.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        hint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: p.muted),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          if (info?.fastAvailable == true && ctl.running && info?.state != SessionState.starting)
            PopupMenuItem(
              value: 'fast',
              height: menuItemHeight,
              child: Row(
                children: [
                  Icon(Icons.bolt, size: 16, color: fast ? p.accent : p.muted),
                  const SizedBox(width: 8),
                  const Text('Fast'),
                  const Spacer(),
                  IgnorePointer(
                    child: Transform.scale(
                      scale: 0.7,
                      child: Switch(value: fast, onChanged: (_) {}),
                    ),
                  ),
                ],
              ),
            ),
          // Ultracode with the levels, one row that turns on and off.
          if (claude && ctl.running)
            PopupMenuItem(
              value: 'ultracode',
              height: menuItemHeight,
              child: Row(
                children: [
                  Icon(Icons.auto_awesome, size: 15, color: (info?.ultracode ?? false) ? p.accent : p.muted),
                  const SizedBox(width: 8),
                  const Text('ultracode'),
                  const Spacer(),
                  IgnorePointer(
                    child: Transform.scale(
                      scale: 0.7,
                      child: Switch(value: info?.ultracode ?? false, onChanged: (_) {}),
                    ),
                  ),
                ],
              ),
            ),
        ],
        child: Container(
          height: _composerControlHeight,
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
          decoration: BoxDecoration(
            border: Border.all(color: enabled ? p.border : p.border.withValues(alpha: 0.5)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.speed, size: 13, color: iconColor),
              if (!compact) ...[
                const SizedBox(width: 5),
                Text(label, style: TextStyle(fontSize: 12, color: enabled ? null : p.idle)),
              ],
              if (fast) ...[
                SizedBox(width: compact ? 3 : 5),
                Tooltip(message: 'Fast 켜짐', child: Icon(Icons.bolt, size: 13, color: p.accent)),
              ],
              // Ultracode on shows here, wherever the effort does.
              if (info?.ultracode ?? false) ...[
                SizedBox(width: compact ? 3 : 5),
                Tooltip(
                  message: 'ultracode 켜짐',
                  child: Icon(Icons.auto_awesome, size: 11, color: p.accent),
                ),
              ],
              if (!compact) ...[const SizedBox(width: 4), Icon(Icons.expand_more, size: 14, color: iconColor)],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _setEffort(String e, SessionInfo? info) async {
    final ok = await guard(context, () async {
      await widget.conn.call('session.setEffort', {
        'id': widget.sessionId,
        // The ultracode row turns it the other way.
        'effort': e == 'ultracode' ? ((info?.ultracode ?? false) ? 'ultracode off' : 'ultracode on') : e,
      });
      return true;
    });
    // Claude Code, Codex and pi switch at once; the others take it at their
    // next start.
    final now = ctl.info;
    if (ok == true && mounted && now != null && ctl.running && !now.claude && !const {'codex', 'pi'}.contains(now.agent)) {
      showToast(context, '다음에 ${josa(_agentShort, '을', '를')} 실행할 때부터 적용됩니다');
    }
  }

  /// [bare] (a very narrow pane): in bypass its shield alone, which the
  /// label beside it left no room for.
  Widget _modeButton(BuildContext context, SessionInfo? info, {bool compact = false, bool bare = false}) {
    final p = Palette.of(context);
    final mode = info?.permissionMode;
    final bypass = mode == PermissionMode.bypass;
    final enabled = (ctl.running || ctl.fresh) && !_switchingMode && widget.conn.fullAccess(ctl.info);
    final outline = bypass
        ? p.red
        : enabled
        ? p.border
        : p.border.withValues(alpha: 0.5);
    return _menuInk(
      PopupMenuButton<String>(
        popUpAnimationStyle: AnimationStyle.noAnimation,
        tooltip: '권한 모드 (⇧Tab)',
        enabled: enabled,
        onSelected: _setMode,
        offset: const Offset(0, -8),
        position: PopupMenuPosition.over,
        constraints: const BoxConstraints(minWidth: 300, maxWidth: 340),
        itemBuilder: (context) => [
          for (final m in PermissionMode.regular)
            PopupMenuItem(
              value: m,
              height: menuItemHeight,
              child: _ModeItem(mode: m, current: mode == m, codex: info?.agent == 'codex'),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: PermissionMode.bypass,
            height: menuItemHeight,
            child: _ModeItem(mode: PermissionMode.bypass, current: bypass, danger: true, codex: info?.agent == 'codex'),
          ),
        ],
        child: Container(
          height: _composerControlHeight,
          padding: EdgeInsets.symmetric(horizontal: bare ? 6 : (compact ? 8 : 10)),
          decoration: BoxDecoration(
            border: Border.all(color: outline),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (bypass && !bare) ...[Icon(Icons.shield, size: 12, color: p.red), const SizedBox(width: 5)],
              if (_switchingMode)
                const Spinner(size: 10)
              else if (bypass && bare)
                Icon(Icons.shield, size: 12, color: p.red, semanticLabel: PermissionMode.label(mode))
              else
                Flexible(
                  child: Text(
                    compact ? PermissionMode.shortLabel(mode) : PermissionMode.label(mode),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: bypass
                          ? p.red
                          : enabled
                          ? p.text
                          : p.idle,
                      fontWeight: bypass ? FontWeight.w600 : null,
                    ),
                  ),
                ),
              // A phone has no room for the chevron; the button still opens.
              if (!compact) ...[
                const SizedBox(width: 4),
                Icon(Icons.expand_more, size: 14, color: enabled ? p.muted : p.idle),
              ],
            ],
          ),
        ),
      ),
      fill: bypass ? p.redSoft : null,
    );
  }

  /// The keyboard's height. Read off the window: a Scaffold above takes
  /// the keyboard out of the MediaQuery it passes down.
  static double _keyboard(BuildContext context) {
    final v = View.of(context);
    return v.viewInsets.bottom / v.devicePixelRatio;
  }

  /// Claude Code's suggestion as a chip to tap (a phone has no Tab), while
  /// the input is empty. [dense]: low enough for the input's button row.
  Widget _suggestionChip({bool dense = false}) => ValueListenableBuilder(
    valueListenable: _input,
    builder: (context, v, _) => v.text.isNotEmpty || _suggestion == null
        ? const SizedBox.shrink()
        : ActionChip(
            avatar: const Icon(Icons.subdirectory_arrow_right, size: 14),
            label: Text(_suggestion!, maxLines: 1, overflow: TextOverflow.ellipsis),
            onPressed: _takeSuggestion,
            materialTapTargetSize: dense ? MaterialTapTargetSize.shrinkWrap : null,
            visualDensity: dense ? VisualDensity.compact : null,
          ),
  );

  /// Between the text of the input and its row of buttons.
  static double _composerGap(bool dense) => dense ? 6 : 8;

  /// The input box, sized from what the conversation has: [room] is its
  /// height (below the header, above the keyboard or the shell panel),
  /// [most] what of it the input may take.
  Widget _composer(
    BuildContext context,
    SessionInfo? info,
    bool compact, {
    double room = double.infinity,
    double most = double.infinity,
  }) {
    final p = Palette.of(context);
    final busy = ctl.busy;
    // Low (a landscape phone with the keyboard up, a short window with
    // the shell open): tighter all round, as on a phone.
    final dense = compact || room < 320;
    // On a short phone the suggestion goes in the button row rather than
    // a line of its own.
    final short = !isDesktop && room < 200;
    // The session's own stays in the list, hidden or not.
    final offered = {for (final a in widget.conn.installedAgents) a.id, info?.agent ?? 'claude'};
    final pickable = [
      for (final a in widget.conn.orderedAgents)
        if (offered.contains(a.id)) a,
    ];
    final picker = info != null && info.fresh && pickable.length > 1;
    final suggest = !isDesktop && !busy && _suggestion != null;
    final files = _attachments.isNotEmpty || _uploading;
    // Many files scroll in a few rows of their own: on a phone (chips 48
    // tall with their touch target) one and a half rows, or one when low.
    final filesMax = isDesktop
        ? min(112.0, max(40.0, room * 0.18))
        : short
        ? 52.0
        : min(80.0, max(52.0, room * 0.2));
    // Past this many lines the input scrolls instead of growing: as many
    // as fit in what is left of [most] (and in a share of the room),
    // so the input never pushes Send off the screen.
    const lineHeight = 21.0;
    final chrome =
        (dense ? 10 : 26) +
        MediaQuery.paddingOf(context).bottom +
        (dense ? 8 : 16) +
        2 +
        _composerControlHeight +
        12 +
        _composerGap(dense) +
        (picker ? 44 : 0) +
        (suggest && !short && _input.text.isEmpty ? 40 : 0) +
        (files ? filesMax : 0);
    final fit = most.isFinite ? ((most - chrome) / lineHeight).floor() : 99;
    final share = room.isFinite ? (room * (isDesktop ? 0.4 : 0.25) / lineHeight).floor() : 99;
    final maxLines = min(fit, share).clamp(1, isDesktop ? 10 : 8);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(compact ? 6 : 24, dense ? 4 : 10, compact ? 6 : 24, dense ? 6 : 16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (picker)
                  AgentPicker(
                    agents: pickable,
                    selected: info.agent ?? 'claude',
                    onPick: (a) async {
                      AppScope.maybeOf(context)?.setLastAgent(a.id);
                      await guard(context, () => widget.conn.setAgent(widget.sessionId, a.id));
                    },
                  ),
                _withSlashList(
                  // With the keyboard up on a phone, swiping the input box down
                  // (around the text, where a drag selects or scrolls) puts
                  // the keyboard away, as dragging the conversation does.
                  _PullDown(
                    enabled: !isDesktop && _keyboard(context) > 0,
                    onPull: () => FocusManager.instance.primaryFocus?.unfocus(),
                    child: Container(
                      padding: dense ? const EdgeInsets.fromLTRB(10, 3, 4, 3) : const EdgeInsets.fromLTRB(12, 6, 8, 5),
                      decoration: BoxDecoration(
                        color: p.panel,
                        border: Border.all(color: p.border),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (files)
                            ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: filesMax),
                              child: Scrollbar(
                                controller: _chips,
                                child: SingleChildScrollView(
                                  controller: _chips,
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      // Those going up first: the one under way, its
                                      // ring and percent, always in the first row.
                                      for (final (i, job) in ctl.uploads.indexed)
                                        _UploadChip(job: job, first: i == 0, onCancel: () => ctl.cancelUpload(job)),
                                      if (ctl.uploads.length > 1)
                                        TextButton(
                                          style: _rowButton(TextButton.styleFrom()),
                                          onPressed: ctl.cancelUploads,
                                          child: Text('${ctl.uploads.length}개 모두 취소'),
                                        ),
                                      for (final a in _attachments)
                                        FileChip(
                                          name: a.$2,
                                          load: () => ctl.download(a.$1),
                                          onDeleted: () => ctl.removeAttachment(a),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          if (suggest && !short) Align(alignment: Alignment.centerLeft, child: _suggestionChip()),
                          TextField(
                            controller: _input,
                            focusNode: _focus,
                            minLines: min(dense ? 1 : 2, maxLines),
                            maxLines: maxLines,
                            // A big paste stays out of the field, as a placeholder.
                            inputFormatters: [_bigPaste],
                            textInputAction: TextInputAction.newline,
                            keyboardType: TextInputType.multiline,
                            contextMenuBuilder: (context, state) => AdaptiveTextSelectionToolbar.buttonItems(
                              anchors: state.contextMenuAnchors,
                              buttonItems: [
                                for (final b in state.contextMenuButtonItems)
                                  if (b.type != ContextMenuButtonType.paste) b,
                                ContextMenuButtonItem(
                                  type: ContextMenuButtonType.paste,
                                  onPressed: () {
                                    state.hideToolbar();
                                    _paste();
                                  },
                                ),
                              ],
                            ),
                            decoration: InputDecoration(
                              hintText: _uploading
                                  ? '파일을 올리는 중… 다 올라가면 보낼 수 있습니다'
                                  : busy
                                  ? (ctl.info?.agent == 'codex'
                                      ? 'Codex 작업 중 · 메시지를 보내 진행 중인 작업에 반영'
                                      : '${josa(_agentShort, '이', '가')} 작업 중입니다 — 보낸 메시지는 대기열에 들어갑니다')
                                  : _suggestion ?? '$_agentShort에게 메시지 — / 로 명령',
                              hintMaxLines: 2,
                              // How to take the suggestion, beside it rather than
                              // after it in the hint, where a long one cut it off.
                              suffixIcon: isDesktop && !busy && _suggestion != null
                                  ? ValueListenableBuilder(
                                      valueListenable: _input,
                                      builder: (context, v, _) => v.text.isNotEmpty
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              padding: const EdgeInsets.only(left: 8),
                                              child: Tooltip(
                                                message: '제안 넣기',
                                                child: MouseRegion(
                                                  cursor: SystemMouseCursors.click,
                                                  child: GestureDetector(
                                                    onTap: _takeSuggestion,
                                                    child: const Kbd('⇥ Tab'),
                                                  ),
                                                ),
                                              ),
                                            ),
                                    )
                                  : null,
                              suffixIconConstraints: const BoxConstraints(),
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: const EdgeInsets.symmetric(vertical: 4),
                            ),
                          ),
                          // Some air between the text and the buttons under it.
                          SizedBox(height: _composerGap(dense)),
                          LayoutBuilder(
                            // Narrow windows lose the hints first, then labels, so
                            // the buttons always stay on screen.
                            builder: (context, box) {
                              final w = box.maxWidth;
                              return Row(
                                children: [
                                  // A browser hands over no file paths to upload from.
                                  if (!kIsWeb) ...[
                                    Builder(
                                      builder: (anchor) => _composerIcon(Icons.attach_file, '파일 첨부', () => _attach(anchor)),
                                    ),
                                    const SizedBox(width: 2),
                                  ],
                                  if (w >= 460)
                                    OutlinedButton(
                                      style: _rowButton(OutlinedButton.styleFrom()),
                                      onPressed: _slash,
                                      child: Text('/명령', style: mono(context, color: p.muted)),
                                    )
                                  // A phone keeps the room for the mode: typing / lists
                                  // the commands as the button does.
                                  else if (w >= 420)
                                    _composerIcon(Icons.keyboard_command_key, '슬래시 명령', _slash),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          // A very narrow pane: the mode as its mark alone.
                                          Flexible(
                                            child: _modeButton(context, info, compact: w < 440, bare: w < 300),
                                          ),
                                          const SizedBox(width: 6),
                                          // A phone's row has no room for the effort's label.
                                          _effortButton(context, info, compact: w < 440),
                                          if (suggest && short) ...[
                                            const SizedBox(width: 6),
                                            Flexible(child: _suggestionChip(dense: true)),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (!compact && isDesktop && w >= 640) ...[
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Kbd('⇧⏎'),
                                        const SizedBox(width: 4),
                                        Text('줄바꿈', style: TextStyle(fontSize: 12, color: p.muted)),
                                      ],
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  if (busy) ...[
                                    if (w >= 520)
                                      AsyncActionButton(
                                        action: () => guard(context, ctl.interrupt),
                                        builder: (onPressed, loading) => OutlinedButton.icon(
                                          style: _rowButton(OutlinedButton.styleFrom()),
                                          onPressed: onPressed,
                                          icon: loading ? Semantics(label: '처리 중', child: const Spinner(size: 14)) : const Icon(Icons.stop, size: 14),
                                          label: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Text('중단'),
                                              if (!compact) ...[const SizedBox(width: 6), const Kbd('Esc')],
                                            ],
                                          ),
                                        ),
                                      )
                                    else
                                      AsyncActionButton(
                                        action: () => guard(context, ctl.interrupt),
                                        builder: (onPressed, loading) => IconBtn(
                                          icon: Icons.stop,
                                          tooltip: '중단 (Esc)',
                                          boxSize: _composerControlHeight,
                                          loading: loading,
                                          onPressed: onPressed,
                                        ),
                                      ),
                                    const SizedBox(width: 6),
                                  ],
                                  Tooltip(
                                    message: _uploading
                                        ? '파일을 올리는 중입니다'
                                        : isDesktop
                                        ? '보내기 (⏎)'
                                        : '보내기',
                                    child: FilledButton(
                                      onPressed: _sending || _uploading ? null : _send,
                                      style: _rowButton(FilledButton.styleFrom()).copyWith(
                                        fixedSize: WidgetStatePropertyAll(Size.square(_composerControlHeight)),
                                        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
                                      ),
                                      child: _sending || _uploading
                                          ? const Spinner(size: 14)
                                          : const Icon(Icons.send_rounded, size: 18, semanticLabel: '보내기'),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The slash command suggestions.
class _SlashList extends StatelessWidget {
  const _SlashList({
    this.files = false,
    this.skills = false,
    this.busy = false,
    required this.commands,
    required this.selected,
    required this.controller,
    required this.onHover,
    required this.onPick,
    this.room = double.infinity,
  });

  /// How tall it can be: the space above the input.
  final double room;

  /// File paths for an "@" mention rather than commands.
  final bool files;
  final bool skills;

  /// The agent works: the commands it refuses meanwhile are dimmed.
  final bool busy;
  final List<SlashCommand> commands;
  final int selected;
  final ScrollController controller;
  final ValueChanged<int> onHover;
  final ValueChanged<SlashCommand> onPick;

  /// A row on one line, and the list's padding above and below its rows.
  static const rowHeight = 34.0;
  static const listPad = 4.0;

  /// The footer under the rows, with its border.
  static const _footer = 27.0;

  /// Below this width a command's row takes two lines: its name (and where
  /// it comes from) on the first, what it does on the second.
  static const _narrow = 440.0;

  static double rowExtent({required bool files, required double width}) => !files && width < _narrow ? 46.0 : rowHeight;

  /// The least the list takes: one row, its padding and its border.
  static double leastHeight({required bool files, required double width}) =>
      rowExtent(files: files, width: width) + listPad * 2 + 2;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth;
        final row = rowExtent(files: files, width: width);
        // Never taller than the room: the footer goes first, then rows, down
        // to one.
        final footer = room >= row * 2 + listPad * 2 + 2 + _footer;
        final listMax = ((footer ? room - _footer : room) - 2).clamp(row + listPad * 2, row * 8 + listPad * 2);
        return Material(
          color: p.panel2,
          elevation: 8,
          shadowColor: Colors.black54,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: p.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: listMax),
                child: ListView.builder(
                  controller: controller,
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: listPad),
                  itemExtent: row,
                  itemCount: commands.length,
                  itemBuilder: (context, i) => files
                      ? _fileRow(context, p, commands[i], i == selected, i)
                      : _row(context, p, commands[i], i == selected, i, twoLines: width < _narrow),
                ),
              ),
              if (footer)
                Container(
                  height: _footer - 1,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: p.border)),
                  ),
                  alignment: Alignment.centerLeft,
                  child: Text(
                    files || skills
                        ? (isDesktop ? '↑↓ 이동 · Tab/⏎ 넣기 · Esc 닫기' : '눌러서 넣기')
                        : (isDesktop ? '↑↓ 이동 · Tab 완성 · ⏎ 실행 · Esc 닫기' : '눌러서 실행'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.muted),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// One row, hovered to select and tapped to pick.
  Widget _tile(Palette p, SlashCommand c, bool on, int i, {required Widget child, bool dim = false}) => MouseRegion(
    cursor: SystemMouseCursors.click,
    onEnter: (_) => onHover(i),
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => onPick(c),
      child: Opacity(
        opacity: dim ? 0.45 : 1,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 4),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(color: on ? p.accentSoft : null, borderRadius: rowRadius),
          child: child,
        ),
      ),
    ),
  );

  /// A path for an "@": the file's own name first, whole where it can be,
  /// then the folder it is in, which is what gets cut short.
  Widget _fileRow(BuildContext context, Palette p, SlashCommand c, bool on, int i) {
    final dir = c.name.endsWith('/');
    final path = dir ? c.name.substring(0, c.name.length - 1) : c.name;
    final cut = path.lastIndexOf('/');
    final name = '${path.substring(cut + 1)}${dir ? '/' : ''}';
    final parent = cut < 0 ? '' : path.substring(0, cut + 1);
    return Tooltip(
      message: c.name,
      waitDuration: rowTooltipWait,
      child: _tile(
        p,
        c,
        on,
        i,
        child: LayoutBuilder(
          builder: (context, box) => Row(
            children: [
              Icon(
                dir ? Icons.folder_outlined : Icons.insert_drive_file_outlined,
                size: 14,
                color: on ? p.accent : p.muted,
              ),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: max(0.0, (box.maxWidth - 22) * (parent.isEmpty ? 1 : 0.75))),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono(context, size: 13, color: on ? p.accent : p.text),
                ),
              ),
              if (parent.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    parent,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, size: 12, color: p.muted),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, Palette p, SlashCommand c, bool on, int i, {required bool twoLines}) {
    final source = switch (c.source) {
      'project' => '프로젝트',
      'user' => '사용자',
      'plugin' => '플러그인',
      'synced' => 'claude.ai',
      'system' => '기본',
      'admin' => '관리자',
      _ => null,
    };
    final refused = busy && c.idleOnly;
    final described = refused ? '작업 중에는 쓸 수 없습니다' : c.description;
    final prefix = skills ? r'$' : '/';
    final name = Tooltip(
      message: '$prefix${c.name}${c.hint.isEmpty ? '' : ' ${c.hint}'}',
      waitDuration: rowTooltipWait,
      child: Text(
        '$prefix${c.name}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: mono(context, size: 13, color: on ? p.accent : p.text),
      ),
    );
    // Its end marks, always at the row's right end.
    final marks = [
      if (c.terminal) ...[
        const SizedBox(width: 8),
        Tooltip(
          message: '결과가 터미널에 표시됩니다',
          child: Icon(Icons.terminal, size: 13, color: p.idle),
        ),
      ],
      if (source != null) ...[const SizedBox(width: 8), Pill(source, color: p.muted, background: p.panel, bold: false)],
    ];
    if (twoLines) {
      // Narrow (a phone, a split pane): the name and its marks, then the
      // hint and what it does under them.
      final under = [if (c.hint.isNotEmpty) c.hint, if (described.isNotEmpty) described].join(' · ');
      return _tile(
        p,
        c,
        on,
        i,
        dim: refused,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: name),
                ...marks,
              ],
            ),
            if (under.isNotEmpty)
              Text(
                under,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
          ],
        ),
      );
    }
    return _tile(
      p,
      c,
      on,
      i,
      dim: refused,
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          return Row(
            children: [
              // The name and hint as wide as they are (up to a share of the
              // row), the description the rest: as Flexibles they left their
              // unused share after the row, and its marks did not line up at
              // the end.
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: min(240, w * 0.4)),
                child: name,
              ),
              if (c.hint.isNotEmpty) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: min(160, w * 0.2)),
                  child: Text(
                    c.hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono(context, size: 12, color: p.idle),
                  ),
                ),
              ],
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  described,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: p.muted),
                ),
              ),
              ...marks,
            ],
          );
        },
      ),
    );
  }
}

class _ModeItem extends StatelessWidget {
  const _ModeItem({required this.mode, required this.current, this.danger = false, this.codex = false});
  final String mode;
  final bool current;
  final bool danger;

  /// Codex's session: its own name for the mode is shown.
  final bool codex;

  /// Codex's permission profile for [mode], as its /permissions names it.
  static String codexName(String mode) => switch (mode) {
    PermissionMode.plan => '읽기 전용 (Read Only)',
    PermissionMode.auto => '알아서 승인 (Approve for me)',
    PermissionMode.bypass => '전체 권한 (Full Access)',
    _ => '승인 요청 (Ask for approval)',
  };

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 20,
            child: danger
                ? Icon(Icons.shield_outlined, size: 15, color: p.red)
                : current
                ? Icon(Icons.check, size: 15, color: p.accent)
                : null,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  PermissionMode.label(mode) + (danger ? ' (bypass)' : ''),
                  style: TextStyle(fontWeight: FontWeight.w500, color: danger ? p.red : p.text),
                ),
                Text(PermissionMode.describe(mode), style: TextStyle(fontSize: 12, color: p.muted)),
                if (codex) Text('Codex: ${codexName(mode)}', style: TextStyle(fontSize: 11, color: p.idle)),
              ],
            ),
          ),
          if (danger && current) Icon(Icons.check, size: 15, color: p.red),
        ],
      ),
    );
  }
}

/// Chat or the bare terminal, for the session header.
class _ViewSwitch extends StatelessWidget {
  const _ViewSwitch({required this.terminal, required this.onChanged});
  final bool terminal;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget seg(bool on, IconData icon, String tip) {
      final sel = terminal == on;
      return Tooltip(
        message: tip,
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: sel ? null : () => onChanged(on),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(color: sel ? p.panel2 : null, borderRadius: BorderRadius.circular(6)),
            child: Icon(icon, size: 15, color: sel ? p.text : p.muted),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [seg(false, Icons.chat_bubble_outline, '채팅으로 보기'), seg(true, Icons.terminal, '터미널로 보기')],
      ),
    );
  }
}

/// Swiped down while [enabled], [child] calls [onPull] (puts the keyboard
/// away). Nothing shows for it.
class _PullDown extends StatefulWidget {
  const _PullDown({required this.enabled, required this.onPull, required this.child});
  final bool enabled;
  final VoidCallback onPull;
  final Widget child;

  @override
  State<_PullDown> createState() => _PullDownState();
}

class _PullDownState extends State<_PullDown> {
  double _pulled = 0;

  @override
  Widget build(BuildContext context) {
    // Always the same tree, only the handlers come and go: wrapping the
    // child when the keyboard comes up would build the input anew, and it
    // would lose the focus that brought the keyboard up.
    final on = widget.enabled;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: on ? (_) => _pulled = 0 : null,
      onVerticalDragUpdate: on
          ? (d) {
              _pulled += d.delta.dy;
              if (_pulled > 16) {
                _pulled = double.negativeInfinity; // once per swipe
                widget.onPull();
              }
            }
          : null,
      child: widget.child,
    );
  }
}

/// The session's shells under the conversation, as in an editor: one
/// shown, the others listed beside it (from two on), more with "+". The
/// first opens in the session's folder the first time; the panel closes
/// when the last one exits.
class _SessionShell extends StatefulWidget {
  const _SessionShell({super.key, required this.conn, required this.sessionId, required this.cwd, this.onClose});
  final ServerConn conn;
  final String sessionId;
  final String cwd;
  final VoidCallback? onClose;

  @override
  State<_SessionShell> createState() => _SessionShellState();
}

class _SessionShellState extends State<_SessionShell> {
  Object? _error;
  bool _opening = false;

  /// The shell shown, by id; the newest when null or gone.
  String? _selected;

  /// Whether any shell ran here yet: the panel closes when the last one
  /// exits, not before the first has opened.
  bool _had = false;

  @override
  void initState() {
    super.initState();
    widget.conn.addListener(_check);
    if (widget.conn.sessionShellsOf(widget.sessionId).isEmpty) {
      _add();
    } else {
      _had = true;
    }
  }

  @override
  void dispose() {
    widget.conn.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!mounted) return;
    final none = widget.conn.sessionShellsOf(widget.sessionId).isEmpty;
    if (_had && !_opening && none) {
      widget.onClose?.call();
    } else {
      setState(() {});
    }
  }

  Future<void> _add() async {
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      final s = await widget.conn.newSessionShell(widget.sessionId, widget.cwd);
      if (mounted) setState(() => _selected = s.id);
      _had = true;
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final shells = widget.conn.sessionShellsOf(widget.sessionId);
    if (shells.isEmpty) {
      if (_error == null) return const Center(child: CircularProgressIndicator());
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('셸을 열지 못했습니다: $_error', style: TextStyle(fontSize: 12, color: p.red)),
            const SizedBox(height: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                OutlinedButton(onPressed: _add, child: const Text('다시 시도')),
                const SizedBox(width: 8),
                TextButton(onPressed: widget.onClose, child: const Text('닫기')),
              ],
            ),
          ],
        ),
      );
    }
    final add = IconBtn(icon: Icons.add, tooltip: '새 터미널', size: 14, loading: _opening, onPressed: _opening ? null : _add);
    final sh = shells.where((s) => s.id == _selected).firstOrNull ?? shells.last;
    final Widget panel = TerminalPanel(
      key: ValueKey(sh.id),
      ctl: widget.conn.shellTerminal(sh),
      title: '셸 · ${sh.shell}',
      subtitle: sh.cwd,
      onClose: widget.onClose,
      actions: [
        add,
        if (WindowScope.of(context) case final w?)
          IconBtn(icon: Icons.tab_outlined, tooltip: '탭으로 열기', size: 14, onPressed: () => w.openShell(sh)),
        AsyncActionButton(
          action: () => guard(context, () => widget.conn.closeShell(sh)),
          builder: (onPressed, loading) => IconBtn(
            icon: Icons.power_settings_new,
            tooltip: '셸 끝내기',
            size: 14,
            onPressed: onPressed,
            loading: loading,
          ),
        ),
      ],
    );
    if (shells.length < 2) return panel;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: panel),
        Container(
          width: 150,
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: p.border)),
          ),
          // The rows' ink paints on this Material: a coloured Container
          // here would hide their hover.
          child: Material(
            color: p.panel,
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              children: [
                for (final (i, s) in shells.indexed)
                  _ShellTab(
                    label: '${s.shell} ${i + 1}',
                    selected: s.id == sh.id,
                    onTap: () => setState(() => _selected = s.id),
                    onClose: () => guard(context, () => widget.conn.closeShell(s)),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// One shell in the list beside the panel. Its end button shows on hover
/// on desktop, and always on the selected row and on phones.
class _ShellTab extends StatefulWidget {
  const _ShellTab({required this.label, required this.selected, required this.onTap, this.onClose});
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  State<_ShellTab> createState() => _ShellTabState();
}

class _ShellTabState extends State<_ShellTab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final color = widget.selected ? p.text : p.muted;
    final end = widget.onClose != null && (_hover || !isDesktop || widget.selected);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: HoverTile(
          chevron: false,
          selected: widget.selected,
          height: rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: rowInset),
          onTap: widget.onTap,
          child: Row(
            children: [
              Icon(Icons.terminal, size: 14, color: color),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: color),
                ),
              ),
              if (end) ...[
                const SizedBox(width: 6),
                IconBtn(icon: Icons.power_settings_new, tooltip: '셸 끝내기', size: 14, onPressed: widget.onClose),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The agents a session not started yet can run, to pick from over its
/// input.
class AgentPicker extends StatelessWidget {
  const AgentPicker({super.key, required this.agents, required this.selected, required this.onPick});
  final List<CodingAgent> agents;
  final String selected;
  final ValueChanged<CodingAgent> onPick;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final a in agents)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Tooltip(
                  message: a.chat ? '${a.name}로 시작 (채팅으로 봅니다)' : '${a.name}로 시작 (터미널로 봅니다)',
                  child: ChoiceChip(
                    avatar: AgentIcon(a.id, size: 14),
                    label: Text(a.name),
                    selected: a.id == selected,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => onPick(a),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shown once the chat is scrolled up from its latest message: a tap
/// takes it back down. (The list is reversed: the latest is at 0.)
class _ToLatest extends StatefulWidget {
  const _ToLatest({required this.controller});
  final ScrollController controller;

  @override
  State<_ToLatest> createState() => _ToLatestState();
}

class _ToLatestState extends State<_ToLatest> {
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_check);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_check);
    super.dispose();
  }

  void _check() {
    final c = widget.controller;
    final shown = c.hasClients && c.offset > 240;
    if (shown != _shown) setState(() => _shown = shown);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return IgnorePointer(
      ignoring: !_shown,
      child: AnimatedOpacity(
        opacity: _shown ? 1 : 0,
        duration: const Duration(milliseconds: 150),
        child: AnimatedScale(
          scale: _shown ? 1 : 0.85,
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          child: Tooltip(
            message: '맨 아래로',
            child: Material(
              color: p.panel2,
              elevation: 4,
              shadowColor: Colors.black54,
              shape: CircleBorder(side: BorderSide(color: p.border)),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => widget.controller.animateTo(
                  0,
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                ),
                child: SizedBox.square(dimension: 36, child: Icon(Icons.arrow_downward, size: 18, color: p.text)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A file going up for the next message: its name and progress, and a
/// button that cancels it.
class _UploadChip extends StatelessWidget {
  const _UploadChip({required this.job, required this.first, required this.onCancel});
  final UploadJob job;
  final bool first;
  final VoidCallback onCancel;

  /// As tall as a [FileChip] beside it shows, and on a phone taking the
  /// same 48 with the room around it, so a row of both lines up.
  static const _visual = 34.0;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      height: _visual,
      margin: EdgeInsets.symmetric(vertical: isDesktop ? 0 : (kMinInteractiveDimension - _visual) / 2),
      padding: const EdgeInsets.only(left: 10, right: 2),
      decoration: BoxDecoration(
        color: p.panel2,
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ValueListenableBuilder(
            valueListenable: job.progress,
            builder: (context, v, _) => SizedBox.square(
              dimension: 14,
              child: first
                  ? CircularProgressIndicator(value: v, strokeWidth: 2, color: p.accent, backgroundColor: p.border)
                  : Icon(Icons.schedule, size: 14, color: p.muted),
            ),
          ),
          const SizedBox(width: 8),
          // The name gives way first: the progress and × always show.
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 200),
              child: Tooltip(
                message: job.name,
                waitDuration: rowTooltipWait,
                child: Text(
                  job.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
          ),
          if (first)
            ValueListenableBuilder(
              valueListenable: job.progress,
              builder: (context, v, _) => v == null
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text('${(v * 100).floor()}%', style: TextStyle(fontSize: 11.5, color: p.muted)),
                    ),
            ),
          IconBtn(icon: Icons.close, tooltip: '올리기 취소', size: 14, onPressed: onCancel),
        ],
      ),
    );
  }
}

/// The effort levels' names and what each is for.
const effortLabels = {
  'auto': ('자동', '모델이 알아서 정합니다'),
  'off': ('끔', '생각 없이 바로 답합니다'),
  'minimal': ('최소', ''),
  'low': ('낮음', '빠르게, 간단한 일에'),
  'medium': ('보통', ''),
  'high': ('높음', '더 깊이 생각합니다'),
  'xhigh': ('매우 높음', ''),
  'max': ('최대', '가장 깊이, 가장 느리게'),
  'ultra': ('울트라', '가장 깊이, 일을 알아서 나눠 맡깁니다'),
};

/// The levels Claude Code takes, when the server lists none for the model.
const _defaultEfforts = ['auto', 'low', 'medium', 'high', 'xhigh', 'max'];

/// The effort popup's rows (id, name, hint): the levels the server lists
/// for the session's model ([SessionInfo.efforts]), else Claude Code's.
List<(String, String, String)> effortItems(List<String>? efforts) => [
  for (final id in efforts ?? _defaultEfforts) (id, effortLabels[id]?.$1 ?? id, effortLabels[id]?.$2 ?? ''),
];

/// The requests waiting on the user, docked in one region at most
/// [maxHeight] tall, however many there are: the oldest in full, its
/// buttons in sight, and the rest behind a "N개 더 보기" that opens them
/// all in one scroll.
class _PendingCards extends StatefulWidget {
  const _PendingCards({super.key, required this.ctl, required this.compact, required this.maxHeight});
  final SessionController ctl;
  final bool compact;
  final double maxHeight;

  @override
  State<_PendingCards> createState() => _PendingCardsState();
}

class _PendingCardsState extends State<_PendingCards> {
  bool _open = false;

  /// The fold row under the cards, about a [MoreButton]'s height.
  static const _foldHeight = 26.0;

  @override
  Widget build(BuildContext context) {
    final reqs = widget.ctl.pending;
    final rest = reqs.length - 1;
    if (rest < 1) _open = false;
    final side = widget.compact ? 10.0 : 24.0;
    // One card fills the region at most, less the gap above it and the
    // fold row under it.
    // Squeezed to almost nothing (a landscape phone with the keyboard up),
    // the fold row goes rather than overflow; the card left still scrolls.
    final fold = rest > 0 && widget.maxHeight >= 8 + _foldHeight * 2;
    final cardMax = max(0.0, widget.maxHeight - 8 - (fold ? _foldHeight : 0));
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(side, 8, side, 0),
        child: Center(
          // As tall as the cards, not the room they may take.
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (i, r) in (_open ? reqs : reqs.take(1)).indexed) ...[
                          if (i > 0) const SizedBox(height: 8),
                          ConstrainedBox(
                            constraints: BoxConstraints(maxHeight: cardMax),
                            child: PermissionCard(
                              key: ValueKey(r.requestId),
                              ctl: widget.ctl,
                              req: r,
                              compact: widget.compact,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (fold)
                  SizedBox(
                    height: _foldHeight,
                    child: MoreButton(
                      label: _open ? '접기' : '다른 요청 $rest개 더 보기',
                      up: _open,
                      onTap: () => setState(() => _open = !_open),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// In place of the input, for a guest who may only read the session.
class _ViewOnlyBar extends StatelessWidget {
  const _ViewOnlyBar();

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: p.panel,
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.visibility_outlined, size: 16, color: p.muted),
          const SizedBox(width: 8),
          Expanded(
            child: Text('보기 전용으로 공유받은 세션입니다. 메시지를 보낼 수 없습니다.', style: TextStyle(fontSize: 12, color: p.muted)),
          ),
        ],
      ),
    );
  }
}

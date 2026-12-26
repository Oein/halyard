import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app.dart';
import '../state/app_state.dart';
import 'desktop_chrome.dart';
import 'keybindings.dart';
import 'ports_screen.dart';
import '../state/session_controller.dart';
import 'theme.dart';
import 'themes.dart';
import 'widgets.dart';
import '../platform/os.dart';

/// The raw Claude Code TUI: a panel under the conversation on desktop.
class TerminalPanel extends StatefulWidget {
  const TerminalPanel({
    super.key,
    required this.ctl,
    this.onClose,
    this.focusRequest = 0,
    this.title = '터미널',
    this.subtitle = '터미널 화면을 그대로 조작합니다',
    this.actions = const [],
  });
  final SessionController ctl;
  final VoidCallback? onClose;

  /// The bar over it, with [onClose]: what it is, and more buttons.
  final String title, subtitle;
  final List<Widget> actions;

  /// Changes when the keyboard moved to this view, so typing lands here.
  final int focusRequest;

  @override
  State<TerminalPanel> createState() => _TerminalPanelState();
}

class _TerminalPanelState extends State<TerminalPanel> {
  final _controller = TerminalController();
  final _focus = FocusNode();
  late final _mods = StickyMods(widget.ctl.terminal);
  String? _error;

  void _openLinkAt(CellOffset cell) {
    final mod = Os.macKeys ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;
    if (!mod && !_touch) return;
    final url = urlAt(widget.ctl.terminal, cell);
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri == null) return;
    final conn = PortScope.of(context);
    final local = localLink(uri);
    if (conn != null && local != null && !conn.profile.local) {
      guard(context, () => previewPort(context, conn, local.$1, path: local.$2));
    } else {
      guard(context, () => openPage(context, uri));
    }
  }

  static bool get _mac => !kIsWeb && Os.isMacOS;

  final _viewKey = GlobalKey<TerminalViewState>();
  MouseCursor _cursor = SystemMouseCursors.text;

  void _setCursor(MouseCursor c) {
    if (c != _cursor) setState(() => _cursor = c);
  }

  void _hoverLink(Offset global) {
    final mod = _mac ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;
    final view = _viewKey.currentState;
    if (!mod || view == null) {
      _setCursor(SystemMouseCursors.text);
      return;
    }
    final render = view.renderTerminal;
    final cell = render.getCellOffset(render.globalToLocal(global));
    _setCursor(urlAt(widget.ctl.terminal, cell) != null ? SystemMouseCursors.click : SystemMouseCursors.text);
  }

  /// The selection, copied; a word in a toast unless [quiet].
  void _copySelection({bool quiet = false}) {
    final sel = _controller.selection;
    if (sel == null) return;
    final text = widget.ctl.terminal.buffer.getText(sel);
    if (text.trim().isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
    if (!quiet) showToast(context, '복사했습니다');
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    widget.ctl.terminal.paste(text);
    _focus.requestFocus();
  }

  /// Clears the screen and what scrolled off it, here (iTerm's ⌘K); the
  /// program draws again on its next output.
  void _clear() {
    _controller.clearSelection();
    widget.ctl.terminal.buffer.clear();
    widget.ctl.terminal.buffer.setCursor(0, 0);
    widget.ctl.terminal.notifyListeners();
  }

  void _zoom(AppState? app, TerminalPrefs prefs, double by) {
    if (app == null) return;
    final size = by == 0 ? const TerminalPrefs().fontSize : (prefs.fontSize + by);
    app.setTerminalPrefs(prefs.copyWith(fontSize: size.clamp(TerminalPrefs.minSize, TerminalPrefs.maxSize)));
  }

  /// iTerm's keys: font size up, down and back, and clearing. ⌘ on a Mac,
  /// Ctrl+Shift elsewhere (Ctrl alone belongs to the program).
  Map<ShortcutActivator, VoidCallback> _keys(AppState? app, TerminalPrefs prefs) {
    final actions = <String, VoidCallback>{
      'terminal.zoomIn': () => _zoom(app, prefs, 1),
      'terminal.zoomOut': () => _zoom(app, prefs, -1),
      'terminal.zoomReset': () => _zoom(app, prefs, 0),
      'terminal.clear': _clear,
    };
    // The user's keys where set (Settings › 단축키), else these.
    final custom = app?.keybindings ?? const <String, String>{};
    return {
      for (final (_, c) in terminalCommands())
        if (shortcutFor(custom, c.id!, c.shortcut) case final key?) key: actions[c.id]!,
    };
  }

  Future<void> _menu(Offset at) async {
    final hasSelection = _controller.selection != null;
    final clear = terminalCommands().firstWhere((c) => c.$2.id == 'terminal.clear').$2;
    final clearKey = shortcutFor(AppScope.maybeOf(context)?.keybindings ?? const {}, 'terminal.clear', clear.shortcut);
    final clearKeys = clearKey == null ? '' : shortcutLabel(clearKey);
    final mod = _mac ? '⌘' : 'Ctrl+';
    final v = await showAppMenu<String>(context, at: at, [
      menuItem('copy', '복사  ${mod}C', enabled: hasSelection),
      menuItem('paste', '붙여넣기  ${mod}V'),
      menuItem('all', '모두 선택  ${mod}A'),
      const PopupMenuDivider(),
      menuItem('clear', '화면 지우기  $clearKeys'),
    ]);
    switch (v) {
      case 'copy':
        _copySelection();
      case 'paste':
        await _paste();
      case 'all':
        _controller.setSelection(
          widget.ctl.terminal.buffer.createAnchor(0, 0),
          widget.ctl.terminal.buffer.createAnchor(widget.ctl.terminal.viewWidth, widget.ctl.terminal.buffer.height - 1),
        );
      case 'clear':
        _clear();
    }
  }

  static bool get _touch => !kIsWeb && (Os.isIOS || Os.isAndroid);

  @override
  void initState() {
    super.initState();
    // Attach after the first layout, once the view knows its size.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        await widget.ctl.attachTerminal(recent: AppScope.maybeOf(context)?.terminalPrefs.recentReplay ?? true);
      } catch (e) {
        if (mounted) setState(() => _error = e.toString());
      }
    });
  }

  @override
  void didUpdateWidget(TerminalPanel old) {
    super.didUpdateWidget(old);
    if (widget.focusRequest != old.focusRequest && widget.focusRequest != 0) _focus.requestFocus();
  }

  @override
  void dispose() {
    unawaited(widget.ctl.detachTerminal());
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    // The theme's terminal colors and the chosen font; the defaults where
    // there is no app state (tests).
    final app = AppScope.maybeOf(context);
    final theme = app?.terminalFor(Theme.of(context).brightness) ?? TerminalThemes.defaultTheme;
    final prefs = app?.terminalPrefs ?? const TerminalPrefs();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.onClose != null)
          Container(
            height: 32,
            padding: const EdgeInsets.only(left: 12, right: 4),
            decoration: BoxDecoration(
              color: p.panel,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            // In a narrow pane the subtitle goes first, then the icon, and
            // the buttons fold into one menu, so closing stays in reach.
            child: LayoutBuilder(
              builder: (context, box) {
                final w = box.maxWidth;
                final title = Text(
                  widget.title,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: p.muted, fontWeight: FontWeight.w500),
                );
                final fold = widget.actions.length > 1 && w < 64 + (widget.actions.length + 1) * smallControlHeight;
                return Row(
                  children: [
                    if (w >= 120) ...[Icon(Icons.terminal, size: 14, color: p.muted), const SizedBox(width: 8)],
                    if (w >= 220) ...[
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: w / 2),
                        child: title,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          widget.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: p.idle),
                        ),
                      ),
                    ] else
                      Expanded(
                        child: Tooltip(message: '${widget.title}\n${widget.subtitle}', child: title),
                      ),
                    if (fold) _FoldedActions(widget.actions) else ...widget.actions,
                    IconBtn(icon: Icons.close, tooltip: '터미널 닫기', size: 14, onPressed: widget.onClose),
                  ],
                );
              },
            ),
          ),
        if (_error != null) Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
        Expanded(
          child: Container(
            color: theme.background,
            child: CallbackShortcuts(
              bindings: _keys(app, prefs),
              child: Listener(
                // A mouse selection is copied when the button comes up.
                onPointerUp: (e) {
                  if (prefs.copyOnSelect && e.kind == PointerDeviceKind.mouse) _copySelection(quiet: true);
                },
                child: MouseRegion(
                  // ⌘/Ctrl over a link: the pointing hand, as it opens on a click.
                  onHover: (e) => _hoverLink(e.position),
                  onExit: (_) => _setCursor(SystemMouseCursors.text),
                  child: TerminalView(
                    key: _viewKey,
                    mouseCursor: _cursor,
                    widget.ctl.terminal,
                    controller: _controller,
                    focusNode: _focus,
                    autofocus: true,
                    // A phone's keyboard tells a backspace only by the field
                    // getting shorter: it keeps a placeholder to shorten.
                    deleteDetection: _touch,
                    // The key bar's Ctrl or Alt, when set, takes the next letter.
                    onTextInput: _mods.apply,
                    // iOS's e-mail keyboard (xterm's default, to keep autocorrect
                    // off) may not offer other languages: a plain one, with
                    // autocorrect, suggestions and smart punctuation off.
                    keyboardType: !kIsWeb && Os.isIOS ? TextInputType.text : TextInputType.emailAddress,
                    // ⌘/Ctrl-click on a link opens it, as in other terminals.
                    onTapUp: (_, cell) => _openLinkAt(cell),
                    // A right click the program does not take: copy, paste, clear.
                    onSecondaryTapDown: (d, _) => _menu(d.globalPosition),
                    // Input goes through the IME, so Korean and other composed
                    // text works (see the patch in packages/xterm).
                    backgroundOpacity: 1,
                    // Claude Code's own colours assume a dark terminal by default.
                    theme: theme,
                    textStyle: prefs.style,
                    cursorType: prefs.cursor,
                    padding: const EdgeInsets.all(6),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_touch) TerminalKeyBar(terminal: widget.ctl.terminal, mods: _mods, onHide: () => _focus.unfocus()),
      ],
    );
  }
}

final _url = RegExp(r"""https?://[^\s<>"'`]+""");

/// The web address under [cell] in [t], if any: a line wrapped onto the
/// next ones is read whole.
String? urlAt(Terminal t, CellOffset cell) {
  final lines = t.buffer.lines;
  if (cell.y < 0 || cell.y >= lines.length) return null;
  var start = cell.y;
  while (start > 0 && lines[start].isWrapped) {
    start--;
  }
  final text = StringBuffer();
  var x = cell.x;
  for (var i = start; i < lines.length; i++) {
    if (i > start && !lines[i].isWrapped) break;
    final line = lines[i];
    if (i < cell.y) x += t.viewWidth;
    for (var c = 0; c < t.viewWidth; c++) {
      final cp = c < line.length ? line.getCodePoint(c) : 0;
      text.write(cp == 0 ? ' ' : String.fromCharCode(cp));
    }
  }
  for (final m in _url.allMatches(text.toString())) {
    if (x >= m.start && x < m.end) {
      return m.group(0)!.replaceFirst(RegExp(r'[.,;:!?)\]}>]+$'), '');
    }
  }
  return null;
}

/// The phone key bar's Ctrl and Alt: set by a tap for the next key, held
/// by a double tap until tapped again.
class StickyMods extends ChangeNotifier {
  StickyMods(this.terminal);
  final Terminal terminal;

  bool ctrl = false, alt = false;
  bool ctrlLocked = false, altLocked = false;

  void tapCtrl() {
    final (on, locked) = _tap(ctrl, ctrlLocked, _lastCtrl);
    ctrl = on;
    ctrlLocked = locked;
    _lastCtrl = DateTime.now();
    notifyListeners();
  }

  void tapAlt() {
    final (on, locked) = _tap(alt, altLocked, _lastAlt);
    alt = on;
    altLocked = locked;
    _lastAlt = DateTime.now();
    notifyListeners();
  }

  DateTime? _lastCtrl, _lastAlt;

  /// Off → on; on, tapped again soon after → locked; otherwise → off.
  (bool, bool) _tap(bool on, bool locked, DateTime? last) {
    if (locked) return (false, false);
    if (on && last != null && DateTime.now().difference(last) < const Duration(milliseconds: 350)) return (true, true);
    return (!on, false);
  }

  /// After a key: what is not locked lets go.
  void _used() {
    if (!ctrlLocked) ctrl = false;
    if (!altLocked) alt = false;
    notifyListeners();
  }

  /// A key from the bar, with the modifiers set.
  void key(TerminalKey k, {bool shift = false}) {
    terminal.keyInput(k, ctrl: ctrl, alt: alt, shift: shift);
    if (ctrl || alt) _used();
  }

  /// Text from the keyboard while a modifier is set: Ctrl makes its first
  /// character a control character, Alt puts ESC before it. False when
  /// nothing is set (the terminal takes the text as it is).
  bool apply(String text) {
    if (!ctrl && !alt || text.isEmpty) return false;
    var first = text[0];
    if (ctrl) first = controlChar(first) ?? first;
    terminal.textInput('${alt ? '\x1b' : ''}$first${text.substring(1)}');
    _used();
    return true;
  }

  /// The control character Ctrl makes of [c]: ^A for a, ^[ (Esc) for [.
  static String? controlChar(String c) {
    final u = c.toLowerCase().codeUnitAt(0);
    if (u >= 0x61 && u <= 0x7a) return String.fromCharCode(u - 0x60);
    return switch (c) {
      ' ' || '@' || '2' => '\x00',
      '[' || '3' => '\x1b',
      '\\' || '4' => '\x1c',
      ']' || '5' => '\x1d',
      '^' || '6' => '\x1e',
      '_' || '-' || '7' => '\x1f',
      '?' || '8' => '\x7f',
      _ => null,
    };
  }
}

/// Keys a phone's keyboard lacks, over it: Esc, Tab, sticky Ctrl and Alt,
/// arrows that repeat while held, and the symbols a shell wants.
class TerminalKeyBar extends StatelessWidget {
  const TerminalKeyBar({super.key, required this.terminal, required this.mods, required this.onHide});
  final Terminal terminal;
  final StickyMods mods;
  final VoidCallback onHide;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget text(String label, String send) => _BarKey(
      label: label,
      mono: true,
      onTap: () {
        if (!mods.apply(send)) terminal.textInput(send);
      },
    );
    return Container(
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 44,
          child: ListenableBuilder(
            listenable: mods,
            builder: (context, _) => ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              children: [
                _BarKey(icon: Icons.keyboard_hide_outlined, tooltip: '키보드 내리기', onTap: onHide),
                const _Gap(),
                _BarKey(label: 'esc', onTap: () => mods.key(TerminalKey.escape)),
                _BarKey(label: 'tab', onTap: () => mods.key(TerminalKey.tab)),
                _BarKey(
                  label: 'ctrl',
                  on: mods.ctrl,
                  locked: mods.ctrlLocked,
                  tooltip: '다음 키에 Ctrl · 두 번 누르면 고정',
                  onTap: mods.tapCtrl,
                ),
                _BarKey(
                  label: 'alt',
                  on: mods.alt,
                  locked: mods.altLocked,
                  tooltip: '다음 키에 Alt · 두 번 누르면 고정',
                  onTap: mods.tapAlt,
                ),
                const _Gap(),
                _BarKey(
                  icon: Icons.keyboard_arrow_left,
                  semanticLabel: '왼쪽 화살표',
                  repeat: true,
                  onTap: () => mods.key(TerminalKey.arrowLeft),
                ),
                _BarKey(
                  icon: Icons.keyboard_arrow_up,
                  semanticLabel: '위 화살표',
                  repeat: true,
                  onTap: () => mods.key(TerminalKey.arrowUp),
                ),
                _BarKey(
                  icon: Icons.keyboard_arrow_down,
                  semanticLabel: '아래 화살표',
                  repeat: true,
                  onTap: () => mods.key(TerminalKey.arrowDown),
                ),
                _BarKey(
                  icon: Icons.keyboard_arrow_right,
                  semanticLabel: '오른쪽 화살표',
                  repeat: true,
                  onTap: () => mods.key(TerminalKey.arrowRight),
                ),
                const _Gap(),
                _BarKey(label: '^C', tooltip: 'Ctrl-C', onTap: () => terminal.textInput('\x03')),
                _BarKey(
                  label: '⇧tab',
                  tooltip: 'Shift-Tab',
                  onTap: () => mods.key(TerminalKey.tab, shift: true),
                ),
                const _Gap(),
                for (final c in const ['/', '-', '|', '~', '`', r'$', '*', '_']) text(c, c),
                const _Gap(),
                _BarKey(label: 'home', onTap: () => mods.key(TerminalKey.home)),
                _BarKey(label: 'end', onTap: () => mods.key(TerminalKey.end)),
                _BarKey(label: 'pgup', onTap: () => mods.key(TerminalKey.pageUp)),
                _BarKey(label: 'pgdn', onTap: () => mods.key(TerminalKey.pageDown)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Gap extends StatelessWidget {
  const _Gap();
  @override
  Widget build(BuildContext context) => const SizedBox(width: 8);
}

/// A key on the bar: a tap (a light tick under the finger); held, an
/// arrow repeats.
class _BarKey extends StatefulWidget {
  const _BarKey({
    this.label,
    this.icon,
    this.tooltip,
    this.semanticLabel,
    this.mono = false,
    this.on = false,
    this.locked = false,
    this.repeat = false,
    required this.onTap,
  });
  final String? label;
  final IconData? icon;
  final String? tooltip;

  /// What a screen reader says for a key with no tooltip (the repeating
  /// arrows), else [tooltip] or [label].
  final String? semanticLabel;
  final bool mono, on, locked, repeat;
  final VoidCallback onTap;

  @override
  State<_BarKey> createState() => _BarKeyState();
}

class _BarKeyState extends State<_BarKey> {
  bool _down = false;
  Timer? _repeat;

  void _press() {
    HapticFeedback.selectionClick();
    widget.onTap();
  }

  void _stop() {
    _repeat?.cancel();
    _repeat = null;
    if (mounted) setState(() => _down = false);
  }

  @override
  void dispose() {
    _repeat?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final fg = widget.on ? p.onAccent : p.text;
    final bg = widget.on ? p.accent : (_down ? Color.alphaBlend(p.pressed, p.panel2) : p.panel2);
    Widget key = AnimatedContainer(
      duration: const Duration(milliseconds: 80),
      constraints: const BoxConstraints(minWidth: 38),
      height: 34,
      margin: const EdgeInsets.only(right: 5),
      padding: const EdgeInsets.symmetric(horizontal: 9),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: widget.locked ? p.text : p.border, width: widget.locked ? 1.5 : 1),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.25), offset: const Offset(0, 1))],
      ),
      child: widget.icon != null
          ? Icon(widget.icon, size: 20, color: fg)
          : Text(
              widget.label!,
              style: TextStyle(
                fontSize: widget.mono ? 15 : 12.5,
                fontWeight: FontWeight.w500,
                color: fg,
                fontFamily: widget.mono ? monoFont : null,
              ),
            ),
    );
    key = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _down = true),
      onTapCancel: _stop,
      onTapUp: (_) {
        _stop();
        _press();
      },
      onLongPressStart: widget.repeat
          ? (_) {
              _press();
              _repeat = Timer.periodic(const Duration(milliseconds: 70), (_) => widget.onTap());
            }
          : null,
      onLongPressEnd: widget.repeat ? (_) => _stop() : null,
      child: key,
    );
    key = MouseRegion(cursor: SystemMouseCursors.click, child: key);
    if (widget.tooltip != null) key = Tooltip(message: widget.tooltip!, child: key);
    return Semantics(button: true, label: widget.semanticLabel ?? widget.tooltip ?? widget.label, child: key);
  }
}

/// A narrow title bar's buttons as one "⋯" menu: each [IconBtn] by its
/// tooltip; anything else stays as it is.
class _FoldedActions extends StatelessWidget {
  const _FoldedActions(this.actions);
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final buttons = actions.whereType<IconBtn>().toList();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ...actions.where((a) => a is! IconBtn),
        if (buttons.isNotEmpty)
          Builder(
            builder: (context) => IconBtn(
              icon: Icons.more_horiz,
              tooltip: '더 보기',
              size: 14,
              onPressed: () async {
                final i = await showAppMenu<int>(context, [
                  for (final (i, b) in buttons.indexed) menuItem(i, b.tooltip, enabled: b.onPressed != null),
                ]);
                if (i != null) buttons[i].onPressed?.call();
              },
            ),
          ),
      ],
    );
  }
}

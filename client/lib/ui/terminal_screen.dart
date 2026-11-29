import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app.dart';
import 'ports_screen.dart';
import '../state/session_controller.dart';
import 'theme.dart';
import 'themes.dart';
import 'widgets.dart';

/// The raw Claude Code TUI: a panel under the conversation on desktop.
class TerminalPanel extends StatefulWidget {
  const TerminalPanel({
    super.key,
    required this.ctl,
    this.onClose,
    this.focusRequest = 0,
    this.title = '터미널',
    this.subtitle = 'Claude Code 화면을 그대로 조작합니다',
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
  String? _error;

  static final _keyStyle = OutlinedButton.styleFrom(
    minimumSize: const Size(0, 32),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.compact,
  );

  void _openLinkAt(CellOffset cell) {
    final mod = Platform.isMacOS ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;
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

  static bool get _touch => !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  @override
  void initState() {
    super.initState();
    // Attach after the first layout, once the view knows its size.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await widget.ctl.attachTerminal();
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

  void _key(String k) => guard(context, () => widget.ctl.key(k));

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
            child: Row(
              children: [
                Icon(Icons.terminal, size: 14, color: p.muted),
                const SizedBox(width: 8),
                Text(
                  widget.title,
                  style: TextStyle(fontSize: 12, color: p.muted, fontWeight: FontWeight.w500),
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
                ...widget.actions,
                IconBtn(icon: Icons.close, tooltip: '터미널 닫기', size: 14, onPressed: widget.onClose),
              ],
            ),
          ),
        if (_error != null) Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
        Expanded(
          child: Container(
            color: theme.background,
            child: TerminalView(
              widget.ctl.terminal,
              controller: _controller,
              focusNode: _focus,
              autofocus: true,
              // A phone's keyboard tells a backspace only by the field
              // getting shorter: it keeps a placeholder to shorten.
              deleteDetection: _touch,
              // ⌘/Ctrl-click on a link opens it, as in other terminals.
              onTapUp: (_, cell) => _openLinkAt(cell),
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
        if (_touch)
          SafeArea(
            top: false,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                children: [
                  // Puts the keyboard away, leaving the terminal to read.
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: OutlinedButton(
                      style: _keyStyle,
                      onPressed: () => _focus.unfocus(),
                      child: const Tooltip(message: '키보드 내리기', child: Icon(Icons.keyboard_hide_outlined, size: 18)),
                    ),
                  ),
                  for (final (label, key) in const [
                    ('Esc', 'esc'),
                    ('Tab', 'tab'),
                    ('⇧Tab', 'shift-tab'),
                    ('↑', 'up'),
                    ('↓', 'down'),
                    ('←', 'left'),
                    ('→', 'right'),
                    ('Enter', 'enter'),
                    ('Ctrl-C', 'ctrl-c'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: OutlinedButton(style: _keyStyle, onPressed: () => _key(key), child: Text(label)),
                    ),
                ],
              ),
            ),
          ),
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

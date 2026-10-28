import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../app.dart';
import '../state/session_controller.dart';
import 'widgets.dart';

/// The raw Claude Code TUI, for anything the chat view cannot do.
class TerminalScreen extends StatefulWidget {
  const TerminalScreen({super.key, required this.ctl});
  final SessionController ctl;

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen> {
  final _controller = TerminalController();
  String? _error;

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
  void dispose() {
    unawaited(widget.ctl.detachTerminal());
    _controller.dispose();
    super.dispose();
  }

  void _key(String k) => guard(context, () => widget.ctl.key(k));

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(title: Text(widget.ctl.info?.title ?? 'Terminal')),
      body: Column(
        children: [
          if (_error != null) Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
          Expanded(
            child: TerminalView(
              widget.ctl.terminal,
              controller: _controller,
              autofocus: true,
              // With a physical keyboard, also feeding the IME's composing
              // text would type characters twice.
              hardwareKeyboardOnly: !_touch,
              backgroundOpacity: 1,
              theme: dark ? TerminalThemes.defaultTheme : _lightTheme,
              textStyle: const TerminalStyle(fontSize: 13, fontFamily: monoFamily, fontFamilyFallback: monoFallback),
              padding: const EdgeInsets.all(6),
            ),
          ),
          if (_touch || MediaQuery.sizeOf(context).width < 600)
            SafeArea(
              top: false,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.all(6),
                child: Row(
                  children: [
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
                        child: OutlinedButton(onPressed: () => _key(key), child: Text(label)),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

const _lightTheme = TerminalTheme(
  cursor: Color(0xFF333333),
  selection: Color(0x40000000),
  foreground: Color(0xFF222222),
  background: Color(0xFFFBFAF8),
  black: Color(0xFF000000),
  red: Color(0xFFC0392B),
  green: Color(0xFF2E7D32),
  yellow: Color(0xFF9A6700),
  blue: Color(0xFF1F5FAD),
  magenta: Color(0xFF8E44AD),
  cyan: Color(0xFF00838F),
  white: Color(0xFFBBBBBB),
  brightBlack: Color(0xFF666666),
  brightRed: Color(0xFFE74C3C),
  brightGreen: Color(0xFF43A047),
  brightYellow: Color(0xFFB7950B),
  brightBlue: Color(0xFF2980B9),
  brightMagenta: Color(0xFF9B59B6),
  brightCyan: Color(0xFF1ABC9C),
  brightWhite: Color(0xFFFFFFFF),
  searchHitBackground: Color(0xFFFFFF2B),
  searchHitBackgroundCurrent: Color(0xFF31FF26),
  searchHitForeground: Color(0xFF000000),
);

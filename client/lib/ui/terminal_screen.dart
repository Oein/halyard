import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../state/session_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// The raw Claude Code TUI: a panel under the conversation on desktop.
class TerminalPanel extends StatefulWidget {
  const TerminalPanel({super.key, required this.ctl, this.onClose});
  final SessionController ctl;
  final VoidCallback? onClose;

  @override
  State<TerminalPanel> createState() => _TerminalPanelState();
}

class _TerminalPanelState extends State<TerminalPanel> {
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
    final p = Palette.of(context);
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
                  '터미널',
                  style: TextStyle(fontSize: 12, color: p.muted, fontWeight: FontWeight.w500),
                ),
                const SizedBox(width: 8),
                Text('Claude Code 화면을 그대로 조작합니다', style: TextStyle(fontSize: 12, color: p.idle)),
                const Spacer(),
                IconBtn(icon: Icons.close, tooltip: '터미널 닫기', size: 14, onPressed: widget.onClose),
              ],
            ),
          ),
        if (_error != null) Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
        Expanded(
          child: Container(
            color: TerminalThemes.defaultTheme.background,
            child: TerminalView(
              widget.ctl.terminal,
              controller: _controller,
              autofocus: true,
              // With a physical keyboard, also feeding the IME's composing
              // text would type characters twice.
              hardwareKeyboardOnly: !_touch,
              backgroundOpacity: 1,
              // Claude Code's own colours assume a dark terminal by default.
              theme: TerminalThemes.defaultTheme,
              textStyle: const TerminalStyle(fontSize: 13, fontFamily: monoFont, fontFamilyFallback: monoFallback),
              padding: const EdgeInsets.all(6),
            ),
          ),
        ),
        if (_touch)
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
    );
  }
}

/// Full-screen terminal, for phones.
class TerminalScreen extends StatelessWidget {
  const TerminalScreen({super.key, required this.ctl});
  final SessionController ctl;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(ctl.info?.title ?? '터미널')),
    body: TerminalPanel(ctl: ctl),
  );
}

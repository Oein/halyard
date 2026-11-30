// Editing the app's shortcuts, as in VS Code: every command with an id,
// searchable, each set by pressing the keys, or back to its own.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

/// The terminal's own keys, editable like the menus' (terminal_screen.dart).
List<(String, Command)> terminalCommands() {
  SingleActivator k(LogicalKeyboardKey key) =>
      isMac ? SingleActivator(key, meta: true) : SingleActivator(key, control: true, shift: true);
  return [
    ('터미널', Command('글자 크게', id: 'terminal.zoomIn', shortcut: k(LogicalKeyboardKey.equal))),
    ('터미널', Command('글자 작게', id: 'terminal.zoomOut', shortcut: k(LogicalKeyboardKey.minus))),
    ('터미널', Command('글자 기본 크기', id: 'terminal.zoomReset', shortcut: k(LogicalKeyboardKey.digit0))),
    ('터미널', Command('화면 지우기', id: 'terminal.clear', shortcut: k(LogicalKeyboardKey.keyK))),
  ];
}

String _keysText(Map<String, String> custom, Command c) {
  final s = shortcutFor(custom, c.id!, c.shortcut);
  return s == null ? '' : shortcutLabel(s);
}

/// The shortcut command [id] has: the user's, else [own].
SingleActivator? shortcutFor(Map<String, String> custom, String id, SingleActivator? own) =>
    custom.containsKey(id) ? decodeShortcut(custom[id]!) : own;

class KeybindingsSettings extends StatefulWidget {
  const KeybindingsSettings({super.key, required this.commands});

  /// The commands (menu path, command with its own shortcut).
  final List<(String, Command)> commands;

  @override
  State<KeybindingsSettings> createState() => _KeybindingsSettingsState();
}

class _KeybindingsSettingsState extends State<KeybindingsSettings> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final app = AppScope.of(context);
    final custom = app.keybindings;
    // One row per id (a command listed twice, as stop/resume, once).
    final seen = <String>{};
    final all = [
      for (final c in [...widget.commands, ...terminalCommands()])
        if (seen.add(c.$2.id!)) c,
    ];
    final q = _query.toLowerCase();
    final rows = [
      for (final (path, c) in all)
        if (q.isEmpty ||
            c.label.toLowerCase().contains(q) ||
            path.toLowerCase().contains(q) ||
            _keysText(custom, c).toLowerCase().contains(q))
          (path, c),
    ];
    // Shortcuts given to more than one command.
    final uses = <String, int>{};
    for (final (_, c) in all) {
      final s = encodeShortcut(shortcutFor(custom, c.id!, c.shortcut));
      if (s.isNotEmpty) uses[s] = (uses[s] ?? 0) + 1;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: TextField(
            decoration: const InputDecoration(
              isDense: true,
              prefixIcon: Icon(Icons.search, size: 16),
              hintText: '명령이나 단축키 검색',
            ),
            onChanged: (v) => setState(() => _query = v.trim()),
          ),
        ),
        Text('줄을 누르고 새 키 조합을 누르면 바뀝니다.', style: TextStyle(fontSize: 12, color: p.muted)),
        const SizedBox(height: 8),
        for (final (path, c) in rows)
          Builder(
            builder: (context) {
              final current = shortcutFor(custom, c.id!, c.shortcut);
              final changed = custom.containsKey(c.id);
              final clash = current != null && (uses[encodeShortcut(current)] ?? 0) > 1;
              return HoverTile(
                chevron: false,
                tooltip: '눌러서 단축키 바꾸기',
                onTap: () async {
                  final got = await recordShortcut(context, c.label);
                  if (got == null) return;
                  app.setKeybinding(c.id!, sameShortcut(got.$1, c.shortcut) ? null : encodeShortcut(got.$1));
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.label.replaceFirst('✓ ', ''),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13),
                            ),
                            Text(
                              path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: p.muted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (clash) ...[
                        Tooltip(
                          message: '다른 명령과 같은 단축키입니다',
                          child: Icon(Icons.warning_amber_rounded, size: 15, color: p.amber),
                        ),
                        const SizedBox(width: 4),
                      ],
                      if (current != null)
                        Kbd(shortcutLabel(current))
                      else
                        Text('없음', style: TextStyle(fontSize: 12, color: p.muted)),
                      SizedBox(
                        width: 30,
                        child: changed
                            ? IconBtn(
                                icon: Icons.undo,
                                tooltip: c.shortcut == null ? '없음으로 되돌리기' : '${shortcutLabel(c.shortcut!)}로 되돌리기',
                                size: 14,
                                onPressed: () => app.setKeybinding(c.id!, null),
                              )
                            : null,
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}

/// Asks for a shortcut: the next key pressed with its modifiers. Null when
/// cancelled; (null,) for none.
Future<(SingleActivator?,)?> recordShortcut(BuildContext context, String label) => showAppDialog<(SingleActivator?,)>(
  context: context,
  builder: (context) => _Recorder(label: label),
);

class _Recorder extends StatefulWidget {
  const _Recorder({required this.label});
  final String label;

  @override
  State<_Recorder> createState() => _RecorderState();
}

class _RecorderState extends State<_Recorder> {
  SingleActivator? _got;

  static final _modifiers = {
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.shift,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.control,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.alt,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.meta,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.fn,
  };

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent || _modifiers.contains(e.logicalKey)) return KeyEventResult.handled;
    final k = HardwareKeyboard.instance;
    setState(() {
      _got = SingleActivator(
        e.logicalKey,
        control: k.isControlPressed,
        alt: k.isAltPressed,
        shift: k.isShiftPressed,
        meta: k.isMetaPressed,
      );
    });
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return AlertDialog(
      title: Text(widget.label.replaceFirst('✓ ', '')),
      content: Focus(
        autofocus: true,
        onKeyEvent: _key,
        child: Container(
          height: 64,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border.all(color: p.accent),
            borderRadius: BorderRadius.circular(8),
          ),
          child: _got == null
              ? Text('키 조합을 누르세요', style: TextStyle(color: p.muted))
              : Text(shortcutLabel(_got!), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, (null,)), child: const Text('단축키 없애기')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(onPressed: _got == null ? null : () => Navigator.pop(context, (_got,)), child: const Text('저장')),
      ],
    );
  }
}

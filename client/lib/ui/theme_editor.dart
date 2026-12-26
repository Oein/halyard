// Picking, making and editing color themes, and the terminal's font: the
// settings' "화면" and "터미널" pages and the theme editor.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../app.dart';
import '../state/app_state.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'themes.dart';
import 'widgets.dart';

/// The themes as cards, with the actions that make and share them.
class ThemePicker extends StatelessWidget {
  const ThemePicker({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = Palette.of(context);
    Widget group(String title, Iterable<AppTheme> themes) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 8),
          child: Text(title, style: TextStyle(fontSize: 12, color: p.muted)),
        ),
        // A phone fits two narrower cards until the previews need a single column.
        LayoutBuilder(
          builder: (context, c) {
            const gap = 12.0;
            final fit = ((c.maxWidth + gap) / (168 + gap)).floor();
            final width = c.maxWidth >= 300 && fit < 2
                ? (c.maxWidth - gap) / 2
                : c.maxWidth.clamp(0.0, 168.0);
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final t in themes)
                  ThemeCard(theme: t, width: width, active: t.id == (t.dark ? app.darkTheme.id : app.lightTheme.id)),
              ],
            );
          },
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        group('다크', app.themes.where((t) => t.dark)),
        group('라이트', app.themes.where((t) => !t.dark)),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: () {
                final base = app.themeFor(Theme.of(context).brightness);
                editTheme(context, _copyOf(base));
              },
              icon: const Icon(Icons.add, size: 16),
              label: const Text('새 테마'),
            ),
            OutlinedButton.icon(
              onPressed: () => _import(context),
              icon: const Icon(Icons.content_paste, size: 16),
              label: const Text('클립보드에서 가져오기'),
            ),
          ],
        ),
      ],
    );
  }

  static Future<void> _import(BuildContext context) async {
    final app = AppScope.read(context);
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    if (!context.mounted) return;
    try {
      final j = jsonDecode(text);
      if (j is! Map<String, dynamic>) throw const FormatException('테마 JSON이 아닙니다');
      var t = AppTheme.fromJson(j);
      if (app.themeById(t.id) != null) t = t.copyWith(id: _newId());
      await app.saveTheme(t);
      await app.useTheme(t);
      if (context.mounted) showToast(context, '"${t.name}" 테마를 가져왔습니다');
    } on FormatException catch (e) {
      if (context.mounted) showToast(context, '가져오지 못했습니다: ${e.message}');
    }
  }
}

String _newId() => 'custom-${DateTime.now().microsecondsSinceEpoch}';

AppTheme _copyOf(AppTheme t) =>
    t.copyWith(id: _newId(), name: '${t.name} 사본', builtIn: false, ui: {...t.ui}, term: {...t.term});

/// Opens the editor on [t]; saving keeps it and shows it.
Future<void> editTheme(BuildContext context, AppTheme t) =>
    showPanel<void>(context, ThemeEditor(theme: t), width: 980, height: 760);

class ThemeCard extends StatelessWidget {
  const ThemeCard({super.key, required this.theme, required this.active, this.width = 168});
  final AppTheme theme;
  final bool active;
  final double width;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final app = AppScope.read(context);
    return SizedBox(
      width: width,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _PickCard(
            on: active,
            tooltip: '${theme.name} 쓰기',
            onTap: () => app.useTheme(theme),
            child: AspectRatio(
              aspectRatio: 16 / 10,
              child: ThemePreview(theme: theme),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              if (active) ...[Icon(Icons.check, size: 14, color: p.accent), const SizedBox(width: 4)],
              Expanded(
                child: Text(
                  theme.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: active ? FontWeight.w600 : null),
                ),
              ),
              const SizedBox(width: 6),
              Builder(
                builder: (bc) => IconBtn(
                  icon: Icons.more_horiz,
                  size: 14,
                  tooltip: '테마 메뉴',
                  onPressed: () async {
                    final v = await showAppMenu<String>(bc, [
                      if (!theme.builtIn) menuItem('edit', '편집'),
                      menuItem('copy', theme.builtIn ? '복제해서 편집' : '복제'),
                      menuItem('export', 'JSON 복사'),
                      if (!theme.builtIn) menuItem('delete', '삭제'),
                    ]);
                    if (v == null || !context.mounted) return;
                    switch (v) {
                      case 'edit':
                        await editTheme(context, theme);
                      case 'copy':
                        await editTheme(context, _copyOf(theme));
                      case 'export':
                        await Clipboard.setData(
                          ClipboardData(text: const JsonEncoder.withIndent('  ').convert(theme.toJson())),
                        );
                        if (context.mounted) showToast(context, '테마 JSON을 복사했습니다');
                      case 'delete':
                        final ok = await confirmAction(
                          context,
                          title: '"${theme.name}" 테마를 지울까요?',
                          body: '쓰고 있었다면 기본 테마로 돌아갑니다.',
                          confirm: '삭제',
                          destructive: true,
                        );
                        if (ok) await app.deleteTheme(theme);
                    }
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A small picture of the app in a theme: sidebar, conversation and
/// terminal.
class ThemePreview extends StatelessWidget {
  const ThemePreview({super.key, required this.theme});
  final AppTheme theme;

  @override
  Widget build(BuildContext context) {
    final p = theme.palette;
    final t = theme.terminal;
    Widget bar(double w, Color c, {double h = 4}) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(2)),
    );
    Widget dot(Color c) => Container(
      width: 6,
      height: 6,
      margin: const EdgeInsets.only(right: 3),
      decoration: BoxDecoration(color: c, shape: BoxShape.circle),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final w = box.maxWidth;
        return ColoredBox(
          color: p.bg,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                width: w * 0.3,
                padding: const EdgeInsets.fromLTRB(5, 7, 5, 5),
                decoration: BoxDecoration(
                  color: p.panel,
                  border: Border(right: BorderSide(color: p.border)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    bar(w * 0.16, p.muted),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(color: p.select, borderRadius: BorderRadius.circular(3)),
                      child: Row(children: [dot(p.accent), bar(w * 0.1, p.text)]),
                    ),
                    const SizedBox(height: 5),
                    Row(children: [dot(p.green), bar(w * 0.12, p.muted)]),
                    const SizedBox(height: 5),
                    Row(children: [dot(p.amber), bar(w * 0.09, p.muted)]),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(7, 7, 7, 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            bar(w * 0.3, p.text),
                            const SizedBox(height: 5),
                            bar(w * 0.45, p.muted, h: 3),
                            const SizedBox(height: 3),
                            bar(w * 0.38, p.muted, h: 3),
                            const Spacer(),
                            Row(
                              children: [
                                Container(
                                  width: w * 0.16,
                                  height: 9,
                                  decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(3)),
                                ),
                                const SizedBox(width: 4),
                                dot(p.red),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    Container(
                      height: box.maxHeight * 0.3,
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      color: t.background,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          bar(w * 0.22, t.foreground, h: 3),
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              for (final c in [t.red, t.green, t.yellow, t.blue, t.magenta, t.cyan]) dot(c),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Sample terminal output in a theme and font.
class TerminalPreview extends StatefulWidget {
  const TerminalPreview({super.key, required this.theme, required this.prefs});
  final TerminalTheme theme;
  final TerminalPrefs prefs;

  @override
  State<TerminalPreview> createState() => _TerminalPreviewState();
}

class _TerminalPreviewState extends State<TerminalPreview> {
  final _terminal = Terminal(maxLines: 40);

  static const _sample =
      '\x1b[1;34m❯\x1b[0m claude \x1b[90m# 미리보기\x1b[0m\r\n'
      '\x1b[32m✓\x1b[0m 테스트 통과  \x1b[33m⚠ 경고 2\x1b[0m  \x1b[31m✗ 실패 1\x1b[0m\r\n'
      '\x1b[35mconst\x1b[0m answer = \x1b[36m42\x1b[0m; \x1b[90m// 0O 1lI\x1b[0m\r\n'
      '\x1b[40m  \x1b[41m  \x1b[42m  \x1b[43m  \x1b[44m  \x1b[45m  \x1b[46m  \x1b[47m  \x1b[0m\r\n'
      '\x1b[100m  \x1b[101m  \x1b[102m  \x1b[103m  \x1b[104m  \x1b[105m  \x1b[106m  \x1b[107m  \x1b[0m\r\n'
      '\x1b[7m 선택된 글자 \x1b[0m 커서 ▸ ';

  @override
  void initState() {
    super.initState();
    _terminal.write(_sample);
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        color: widget.theme.background,
        padding: const EdgeInsets.all(8),
        child: TerminalView(
          _terminal,
          readOnly: true,
          autofocus: false,
          alwaysShowCursor: true,
          backgroundOpacity: 1,
          theme: widget.theme,
          textStyle: widget.prefs.style,
          cursorType: widget.prefs.cursor,
        ),
      ),
    );
  }
}

/// The terminal's colors, apart from the app's: any theme's, or the app
/// theme's own.
class TerminalThemePicker extends StatelessWidget {
  const TerminalThemePicker({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = Palette.of(context);
    final follow = app.terminalThemeId == null || app.themeById(app.terminalThemeId!) == null;
    final current = app.themeFor(Theme.of(context).brightness);
    Widget card({
      required String id,
      required String name,
      required TerminalTheme t,
      required bool on,
      required VoidCallback tap,
    }) => SizedBox(
      width: 168,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _PickCard(key: ValueKey('term-$id'), on: on, tooltip: '터미널 색: $name', onTap: tap, child: _TerminalSwatch(t)),
          const SizedBox(height: 4),
          Row(
            children: [
              if (on) ...[Icon(Icons.check, size: 14, color: p.accent), const SizedBox(width: 4)],
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: on ? FontWeight.w600 : null),
                ),
              ),
            ],
          ),
        ],
      ),
    );
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      children: [
        card(id: 'follow', name: '앱 테마 따라가기', t: current.terminal, on: follow, tap: () => app.setTerminalTheme(null)),
        for (final th in app.themes)
          card(
            id: th.id,
            name: th.name,
            t: th.terminal,
            on: !follow && app.terminalThemeId == th.id,
            tap: () => app.setTerminalTheme(th.id),
          ),
      ],
    );
  }
}

/// A pickable card in a grid of themes: an accent edge when [on], a
/// stronger edge on hover.
class _PickCard extends StatefulWidget {
  const _PickCard({super.key, required this.on, required this.onTap, required this.tooltip, required this.child});
  final bool on;
  final VoidCallback onTap;
  final String tooltip;
  final Widget child;

  @override
  State<_PickCard> createState() => _PickCardState();
}

class _PickCardState extends State<_PickCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final on = widget.on;
    return Tooltip(
      message: widget.tooltip,
      waitDuration: rowTooltipWait,
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onHover: (h) => setState(() => _hover = h),
        onTap: widget.onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: on ? p.accent : (_hover ? p.muted : p.border), width: on ? 2 : 1),
          ),
          padding: EdgeInsets.all(on ? 1 : 2),
          child: ClipRRect(borderRadius: BorderRadius.circular(6), child: widget.child),
        ),
      ),
    );
  }
}

/// A terminal's colors at a glance: a prompt line and the ANSI colors.
class _TerminalSwatch extends StatelessWidget {
  const _TerminalSwatch(this.t);
  final TerminalTheme t;

  @override
  Widget build(BuildContext context) {
    Widget dot(Color c) => Container(
      width: 9,
      height: 9,
      margin: const EdgeInsets.only(right: 3),
      decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(2)),
    );
    final style = TextStyle(fontFamily: monoFont, fontFamilyFallback: monoFallback, fontSize: 10.5, height: 1.3);
    return Container(
      height: 64,
      color: t.background,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '❯ ',
                  style: TextStyle(color: t.blue),
                ),
                TextSpan(
                  text: 'claude ',
                  style: TextStyle(color: t.foreground),
                ),
                TextSpan(
                  text: '✓',
                  style: TextStyle(color: t.green),
                ),
              ],
            ),
            style: style,
          ),
          const Spacer(),
          Row(
            children: [
              for (final c in [t.red, t.green, t.yellow, t.blue, t.magenta, t.cyan, t.white]) dot(c),
            ],
          ),
        ],
      ),
    );
  }
}

/// The terminal's font, size, line spacing and cursor.
class TerminalSettings extends StatelessWidget {
  const TerminalSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = Palette.of(context);
    final prefs = app.terminalPrefs;
    final known = terminalFonts.any((f) => f.$1 == prefs.fontFamily);
    Widget row(String label, Widget control) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(width: 110, child: Text(label)),
          Expanded(child: control),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row(
          '글꼴',
          Row(
            children: [
              Flexible(
                child: DropdownButton<String>(
                  value: known ? prefs.fontFamily : '',
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (final (family, label) in terminalFonts) DropdownMenuItem(value: family, child: Text(label)),
                    DropdownMenuItem(value: '', child: Text(known ? '직접 입력…' : '${prefs.fontFamily} (직접 입력)')),
                  ],
                  onChanged: (v) async {
                    if (v == null) return;
                    if (v.isNotEmpty) return app.setTerminalPrefs(prefs.copyWith(fontFamily: v));
                    final name = await promptText(
                      context,
                      title: '터미널 글꼴',
                      initial: known ? '' : prefs.fontFamily,
                      hint: '설치된 글꼴의 이름 (예: Iosevka)',
                    );
                    if (name != null && name.trim().isNotEmpty) {
                      app.setTerminalPrefs(prefs.copyWith(fontFamily: name.trim()));
                    }
                  },
                ),
              ),
            ],
          ),
        ),
        row(
          '크기',
          Row(
            children: [
              Expanded(
                child: Slider(
                  value: prefs.fontSize,
                  min: TerminalPrefs.minSize,
                  max: TerminalPrefs.maxSize,
                  divisions: ((TerminalPrefs.maxSize - TerminalPrefs.minSize) * 2).round(),
                  onChanged: (v) => app.setTerminalPrefs(prefs.copyWith(fontSize: v), save: false),
                  onChangeEnd: (v) => app.setTerminalPrefs(prefs.copyWith(fontSize: v)),
                ),
              ),
              SizedBox(width: 48, child: Text('${_num(prefs.fontSize)}pt', textAlign: TextAlign.end)),
            ],
          ),
        ),
        row(
          '줄 간격',
          Row(
            children: [
              Expanded(
                child: Slider(
                  value: prefs.lineHeight,
                  min: TerminalPrefs.minHeight,
                  max: TerminalPrefs.maxHeight,
                  divisions: ((TerminalPrefs.maxHeight - TerminalPrefs.minHeight) * 20).round(),
                  onChanged: (v) => app.setTerminalPrefs(prefs.copyWith(lineHeight: v), save: false),
                  onChangeEnd: (v) => app.setTerminalPrefs(prefs.copyWith(lineHeight: v)),
                ),
              ),
              SizedBox(width: 48, child: Text(prefs.lineHeight.toStringAsFixed(2), textAlign: TextAlign.end)),
            ],
          ),
        ),
        row(
          '커서',
          Align(
            alignment: Alignment.centerLeft,
            child: SegmentedButton<TerminalCursorType>(
              segments: const [
                ButtonSegment(value: TerminalCursorType.block, label: Text('블록')),
                ButtonSegment(value: TerminalCursorType.underline, label: Text('밑줄')),
                ButtonSegment(value: TerminalCursorType.verticalBar, label: Text('세로선')),
              ],
              selected: {prefs.cursor},
              showSelectedIcon: false,
              onSelectionChanged: (s) => app.setTerminalPrefs(prefs.copyWith(cursor: s.first)),
            ),
          ),
        ),
        row(
          '빠른 복원',
          Row(
            children: [
              Switch(
                value: prefs.recentReplay,
                onChanged: (on) => app.setTerminalPrefs(prefs.copyWith(recentReplay: on)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '터미널을 다시 열거나 출력이 밀리면 최근 60 KiB만 복원합니다. 변경 후 터미널을 다시 열어 주세요.',
                  style: TextStyle(fontSize: 12, color: p.muted),
                ),
              ),
            ],
          ),
        ),
        row(
          '선택',
          Align(
            alignment: Alignment.centerLeft,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Switch(
                  value: prefs.copyOnSelect,
                  onChanged: (on) => app.setTerminalPrefs(prefs.copyWith(copyOnSelect: on)),
                ),
                const SizedBox(width: 8),
                Text('마우스로 선택하면 바로 복사 (iTerm처럼)', style: TextStyle(fontSize: 12, color: p.muted)),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 190,
          child: TerminalPreview(theme: app.terminalFor(Theme.of(context).brightness), prefs: prefs),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                '목록에 없는 글꼴도 이 기기에 설치되어 있으면 이름으로 쓸 수 있습니다. 없는 글꼴은 기본 글꼴로 보입니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
            TextButton(onPressed: () => app.setTerminalPrefs(const TerminalPrefs()), child: const Text('기본값으로')),
          ],
        ),
      ],
    );
  }

  static String _num(double v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
}

/// Edits a theme: its name, light or dark, the app's colors and the
/// terminal's, with a live preview.
class ThemeEditor extends StatefulWidget {
  const ThemeEditor({super.key, required this.theme});
  final AppTheme theme;

  @override
  State<ThemeEditor> createState() => _ThemeEditorState();
}

class _ThemeEditorState extends State<ThemeEditor> {
  late final _name = TextEditingController(text: widget.theme.name);
  late Brightness _brightness = widget.theme.brightness;
  late final Map<String, Color> _ui = {...widget.theme.ui};
  late final Map<String, Color> _term = {
    for (final k in termColorKeys) k: widget.theme.term[k] ?? widget.theme.terminal.foreground,
  };

  AppTheme get _theme => widget.theme.copyWith(
    name: _name.text.trim().isEmpty ? widget.theme.name : _name.text.trim(),
    brightness: _brightness,
    ui: {..._ui},
    term: {..._term},
    builtIn: false,
  );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final app = AppScope.read(context);
    final t = _theme;
    await app.saveTheme(t);
    await app.useTheme(t);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _pick(Map<String, Color> into, String key, String label) async {
    final c = await pickColor(context, into[key]!, title: label);
    if (c != null && mounted) setState(() => into[key] = c);
  }

  Widget _swatches(String title, List<String> keys, Map<String, String> labels, Map<String, Color> colors) {
    final p = Palette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(padding: const EdgeInsets.only(top: 18, bottom: 8), child: SectionLabel(title)),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final k in keys)
              SizedBox(
                width: 196,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _pick(colors, k, labels[k]!),
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      border: Border.all(color: p.border),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        _Swatch(colors[k]!),
                        const SizedBox(width: 8),
                        Expanded(child: Text(labels[k]!, maxLines: 1, overflow: TextOverflow.ellipsis)),
                        Text(colorHex(colors[k]!), style: mono(context, size: 11, color: p.muted)),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = _theme;
    final app = AppScope.of(context);
    final form = ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _name,
                decoration: const InputDecoration(labelText: '이름'),
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: 12),
            SegmentedButton<Brightness>(
              segments: const [
                ButtonSegment(value: Brightness.dark, label: Text('다크')),
                ButtonSegment(value: Brightness.light, label: Text('라이트')),
              ],
              selected: {_brightness},
              showSelectedIcon: false,
              onSelectionChanged: (s) => setState(() => _brightness = s.first),
            ),
          ],
        ),
        _swatches('앱', uiColorKeys, uiColorLabels, _ui),
        _swatches('터미널', termColorKeys.take(4).toList(), termColorLabels, _term),
        _swatches('터미널 ANSI 색', termColorKeys.skip(4).toList(), termColorLabels, _term),
      ],
    );
    final preview = Container(
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(left: BorderSide(color: p.border)),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel('미리보기'),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: AspectRatio(
              aspectRatio: 16 / 10,
              child: ThemePreview(theme: t),
            ),
          ),
          const SizedBox(height: 12),
          // Real controls in the theme being made.
          Theme(
            data: buildTheme(_brightness, palette: t.palette),
            child: Builder(
              builder: (context) => Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: t.palette.bg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: t.palette.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('에이전트에게 보낸 메시지', style: TextStyle(color: t.palette.text)),
                    Text('흐린 설명 글자', style: TextStyle(fontSize: 12, color: t.palette.muted)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        FilledButton(onPressed: () {}, child: const Text('보내기')),
                        const SizedBox(width: 8),
                        OutlinedButton(onPressed: () {}, child: const Text('취소')),
                        const Spacer(),
                        Switch(value: true, onChanged: (_) {}),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      children: [
                        Pill('작업 중', color: t.palette.accent),
                        Pill('대기', color: t.palette.amber),
                        Pill('완료', color: t.palette.green),
                        Pill('오류', color: t.palette.red),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: TerminalPreview(theme: t.terminal, prefs: app.terminalPrefs),
          ),
        ],
      ),
    );
    return Scaffold(
      appBar: PanelHeader(
        title: widget.theme.builtIn || app.themeById(widget.theme.id) == null ? '새 테마' : '테마 편집',
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
          const SizedBox(width: 6),
          FilledButton(onPressed: _save, child: const Text('저장하고 쓰기')),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, box) => box.maxWidth < 760
            ? Column(
                children: [
                  Expanded(child: form),
                  SizedBox(height: 360, child: preview),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: form),
                  SizedBox(width: 360, child: preview),
                ],
              ),
      ),
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch(this.color, {this.size = 22});
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(5),
      border: Border.all(color: Palette.of(context).border),
    ),
  );
}

/// A color by hue, saturation, brightness and opacity, or typed as hex.
Future<Color?> pickColor(BuildContext context, Color initial, {String? title}) => showAppDialog<Color>(
  context: context,
  builder: (_) => _ColorDialog(initial: initial, title: title),
);

class _ColorDialog extends StatefulWidget {
  const _ColorDialog({required this.initial, this.title});
  final Color initial;
  final String? title;

  @override
  State<_ColorDialog> createState() => _ColorDialogState();
}

class _ColorDialogState extends State<_ColorDialog> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial);
  late final _hex = TextEditingController(text: colorHex(widget.initial));

  Color get _color => _hsv.toColor();

  void _set(HSVColor c) => setState(() {
    _hsv = c;
    _hex.text = colorHex(_color);
  });

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget slider(String label, double value, double max, ValueChanged<double> on, List<Color> track) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 12, color: p.muted)),
        Stack(
          alignment: Alignment.center,
          children: [
            Container(
              height: 8,
              margin: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                gradient: LinearGradient(colors: track),
              ),
            ),
            SliderTheme(
              data: SliderTheme.of(context)
                  .copyWith(activeTrackColor: Colors.transparent, inactiveTrackColor: Colors.transparent),
              child: Slider(value: value, max: max, onChanged: on),
            ),
          ],
        ),
      ],
    );
    final h = _hsv;
    return AlertDialog(
      title: Text(widget.title ?? '색 고르기'),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _Swatch(widget.initial, size: 40),
                const SizedBox(width: 6),
                Icon(Icons.arrow_forward, size: 16, color: p.muted),
                const SizedBox(width: 6),
                _Swatch(_color, size: 40),
                const SizedBox(width: 16),
                Expanded(
                  child: TextField(
                    controller: _hex,
                    style: mono(context, size: 13),
                    decoration: const InputDecoration(labelText: 'HEX (#RRGGBB, #AARRGGBB)'),
                    onChanged: (v) {
                      final c = parseHex(v);
                      if (c != null) setState(() => _hsv = HSVColor.fromColor(c));
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            slider('색상', h.hue, 360, (v) => _set(h.withHue(v)), [
              for (var i = 0; i <= 6; i++) HSVColor.fromAHSV(1, i * 60.0 % 360, 1, 1).toColor(),
            ]),
            slider('채도', h.saturation, 1, (v) => _set(h.withSaturation(v)), [
              h.withSaturation(0).withAlpha(1).toColor(),
              h.withSaturation(1).withAlpha(1).toColor(),
            ]),
            slider('밝기', h.value, 1, (v) => _set(h.withValue(v)), [
              Colors.black,
              h.withValue(1).withAlpha(1).toColor(),
            ]),
            slider('불투명도', h.alpha, 1, (v) => _set(h.withAlpha(v)), [
              h.withAlpha(0).toColor(),
              h.withAlpha(1).toColor(),
            ]),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(autofocus: true, onPressed: () => Navigator.pop(context, _color), child: const Text('확인')),
      ],
    );
  }
}

/// How much a split pane without the focus darkens.
class DimSetting extends StatelessWidget {
  const DimSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = Palette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(child: Text('포커스 없는 영역 어둡게')),
            Text(app.unfocusedDim == 0 ? '끔' : '${(app.unfocusedDim * 100).round()}%'),
          ],
        ),
        Slider(
          value: app.unfocusedDim,
          max: AppState.maxDim,
          divisions: 16,
          onChanged: (v) => app.setUnfocusedDim(v),
          onChangeEnd: (v) => app.setUnfocusedDim(v, save: true),
        ),
        Text('화면을 나눴을 때, 지금 쓰고 있지 않은 영역을 얼마나 어둡게 할지 정합니다.', style: TextStyle(fontSize: 12, color: p.muted)),
      ],
    );
  }
}

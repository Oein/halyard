// Color themes: the app's palette and the terminal's colors together, the
// built-in ones and those made in the theme editor, and the terminal's
// font settings.
//
// A theme names a handful of colors (background, panels, text, accent,
// status colors); the rest of the palette is worked out from them, unless
// the theme names those too.
import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import 'theme.dart';

/// The colors a theme sets for the app, in the editor's order.
const uiColorKeys = ['bg', 'panel', 'panel2', 'border', 'text', 'muted', 'accent', 'green', 'red', 'amber'];

const uiColorLabels = {
  'bg': '배경',
  'panel': '패널',
  'panel2': '패널 (진하게)',
  'border': '테두리',
  'text': '글자',
  'muted': '흐린 글자',
  'accent': '강조색',
  'green': '완료·추가',
  'red': '오류·삭제',
  'amber': '대기·경고',
};

/// The terminal's colors: the four basics, then the 16 ANSI colors.
const termColorKeys = [
  'foreground',
  'background',
  'cursor',
  'selection',
  'black',
  'red',
  'green',
  'yellow',
  'blue',
  'magenta',
  'cyan',
  'white',
  'brightBlack',
  'brightRed',
  'brightGreen',
  'brightYellow',
  'brightBlue',
  'brightMagenta',
  'brightCyan',
  'brightWhite',
];

const termColorLabels = {
  'foreground': '글자',
  'background': '배경',
  'cursor': '커서',
  'selection': '선택 영역',
  'black': '검정',
  'red': '빨강',
  'green': '초록',
  'yellow': '노랑',
  'blue': '파랑',
  'magenta': '자홍',
  'cyan': '청록',
  'white': '흰색',
  'brightBlack': '밝은 검정',
  'brightRed': '밝은 빨강',
  'brightGreen': '밝은 초록',
  'brightYellow': '밝은 노랑',
  'brightBlue': '밝은 파랑',
  'brightMagenta': '밝은 자홍',
  'brightCyan': '밝은 청록',
  'brightWhite': '밝은 흰색',
};

String colorHex(Color c) {
  final argb = c.toARGB32();
  final rgb = (argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase();
  final a = argb >>> 24;
  return a == 0xFF ? '#$rgb' : '#${a.toRadixString(16).padLeft(2, '0').toUpperCase()}$rgb';
}

/// "#RRGGBB" or "#AARRGGBB", with or without the "#".
Color? parseHex(String s) {
  var h = s.trim();
  if (h.startsWith('#')) h = h.substring(1);
  if (h.length == 3) h = h.split('').map((c) => '$c$c').join();
  if (h.length == 6) h = 'FF$h';
  if (h.length != 8) return null;
  final v = int.tryParse(h, radix: 16);
  return v == null ? null : Color(v);
}

class AppTheme {
  AppTheme({
    required this.id,
    required this.name,
    required this.brightness,
    required this.ui,
    required this.term,
    this.builtIn = false,
  });

  final String id;
  final String name;
  final Brightness brightness;

  /// [uiColorKeys], and optionally any other [Palette] field by name.
  final Map<String, Color> ui;

  /// [termColorKeys].
  final Map<String, Color> term;
  final bool builtIn;

  bool get dark => brightness == Brightness.dark;

  /// Worked out once: a new palette each time would make a new app
  /// theme on every rebuild, and Flutter animates between themes.
  late final Palette palette = paletteFrom(ui, brightness);

  late final TerminalTheme terminal = _terminal();

  TerminalTheme _terminal() {
    Color t(String k) => term[k] ?? _fallbackTerm[k]!;
    return TerminalTheme(
      cursor: t('cursor'),
      selection: t('selection'),
      foreground: t('foreground'),
      background: t('background'),
      black: t('black'),
      red: t('red'),
      green: t('green'),
      yellow: t('yellow'),
      blue: t('blue'),
      magenta: t('magenta'),
      cyan: t('cyan'),
      white: t('white'),
      brightBlack: t('brightBlack'),
      brightRed: t('brightRed'),
      brightGreen: t('brightGreen'),
      brightYellow: t('brightYellow'),
      brightBlue: t('brightBlue'),
      brightMagenta: t('brightMagenta'),
      brightCyan: t('brightCyan'),
      brightWhite: t('brightWhite'),
      searchHitBackground: const Color(0XFFFFFF2B),
      searchHitBackgroundCurrent: const Color(0XFF31FF26),
      searchHitForeground: const Color(0XFF000000),
    );
  }

  AppTheme copyWith({
    String? id,
    String? name,
    Brightness? brightness,
    Map<String, Color>? ui,
    Map<String, Color>? term,
    bool? builtIn,
  }) => AppTheme(
    id: id ?? this.id,
    name: name ?? this.name,
    brightness: brightness ?? this.brightness,
    ui: ui ?? this.ui,
    term: term ?? this.term,
    builtIn: builtIn ?? this.builtIn,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'brightness': dark ? 'dark' : 'light',
    'ui': {for (final e in ui.entries) e.key: colorHex(e.value)},
    'terminal': {for (final e in term.entries) e.key: colorHex(e.value)},
  };

  /// Throws [FormatException] for something that is not a theme.
  factory AppTheme.fromJson(Map<String, dynamic> j) {
    Map<String, Color> colors(Object? m, List<String> required) {
      if (m is! Map) throw const FormatException('색상 목록이 없습니다');
      final out = <String, Color>{};
      for (final e in m.entries) {
        final c = parseHex('${e.value}');
        if (c == null) throw FormatException('${e.key}: 색상이 아닙니다 (${e.value})');
        out['${e.key}'] = c;
      }
      final missing = required.where((k) => !out.containsKey(k));
      if (missing.isNotEmpty) throw FormatException('빠진 색상: ${missing.join(', ')}');
      return out;
    }

    final name = j['name'];
    if (name is! String || name.trim().isEmpty) throw const FormatException('이름이 없습니다');
    return AppTheme(
      id: j['id'] as String? ?? 'custom-${DateTime.now().microsecondsSinceEpoch}',
      name: name.trim(),
      brightness: j['brightness'] == 'light' ? Brightness.light : Brightness.dark,
      ui: colors(j['ui'], uiColorKeys),
      term: colors(j['terminal'], termColorKeys),
    );
  }
}

/// A palette from a theme's colors: those it names, the rest worked out.
Palette paletteFrom(Map<String, Color> c, Brightness b) {
  final dark = b == Brightness.dark;
  Color k(String key) => c[key] ?? (dark ? _darkSeeds : _lightSeeds)[key]!;
  final bg = k('bg'), panel = k('panel'), panel2 = k('panel2'), text = k('text'), muted = k('muted');
  final accent = k('accent'), green = k('green'), red = k('red'), amber = k('amber');
  Color alpha(Color x, int a) => x.withAlpha(a);
  Color or(String key, Color worked) => c[key] ?? worked;
  return Palette(
    bg: bg,
    panel: panel,
    panel2: panel2,
    border: k('border'),
    code: or('code', dark ? Color.lerp(bg, Colors.black, 0.25)! : Color.lerp(bg, panel2, 0.5)!),
    text: text,
    muted: muted,
    idle: or('idle', Color.lerp(muted, bg, 0.3)!),
    accent: accent,
    onAccent: or('onAccent', accent.computeLuminance() > 0.35 ? Color.lerp(bg, Colors.black, 0.5)! : Colors.white),
    accentSoft: or('accentSoft', alpha(accent, dark ? 0x24 : 0x1A)),
    accentLine: or('accentLine', alpha(accent, 0x59)),
    green: green,
    red: red,
    redSoft: or('redSoft', alpha(red, dark ? 0x14 : 0x0F)),
    amber: amber,
    amberSoft: or('amberSoft', alpha(amber, dark ? 0x14 : 0x0F)),
    amberLine: or('amberLine', alpha(amber, 0x59)),
    addBg: or('addBg', alpha(green, dark ? 0x1F : 0x1A)),
    delBg: or('delBg', alpha(red, dark ? 0x1F : 0x17)),
    select: or('select', Color.lerp(panel2, accent, dark ? 0.08 : 0.06)!),
    // Translucent, laid over whatever the row is (see Palette.hover).
    hover: or('hover', alpha(text, 0x12)),
  );
}

Map<String, Color> _paletteMap(Palette p) => {
  'bg': p.bg,
  'panel': p.panel,
  'panel2': p.panel2,
  'border': p.border,
  'code': p.code,
  'text': p.text,
  'muted': p.muted,
  'idle': p.idle,
  'accent': p.accent,
  'onAccent': p.onAccent,
  'accentSoft': p.accentSoft,
  'accentLine': p.accentLine,
  'green': p.green,
  'red': p.red,
  'redSoft': p.redSoft,
  'amber': p.amber,
  'amberSoft': p.amberSoft,
  'amberLine': p.amberLine,
  'addBg': p.addBg,
  'delBg': p.delBg,
  'select': p.select,
  'hover': p.hover,
};

final _darkSeeds = _paletteMap(Palette.dark);
final _lightSeeds = _paletteMap(Palette.light);

Map<String, Color> _term(TerminalTheme t) => {
  'foreground': t.foreground,
  'background': t.background,
  'cursor': t.cursor,
  'selection': t.selection,
  'black': t.black,
  'red': t.red,
  'green': t.green,
  'yellow': t.yellow,
  'blue': t.blue,
  'magenta': t.magenta,
  'cyan': t.cyan,
  'white': t.white,
  'brightBlack': t.brightBlack,
  'brightRed': t.brightRed,
  'brightGreen': t.brightGreen,
  'brightYellow': t.brightYellow,
  'brightBlue': t.brightBlue,
  'brightMagenta': t.brightMagenta,
  'brightCyan': t.brightCyan,
  'brightWhite': t.brightWhite,
};

final _fallbackTerm = _term(TerminalThemes.defaultTheme);

Map<String, Color> _hex(Map<String, int> m) => {for (final e in m.entries) e.key: Color(0xFF000000 | e.value)};

/// Terminal colors from [base]: fg, bg, cursor, then the 16 ANSI colors.
Map<String, Color> _ansi(int fg, int bg, int cursor, int selection, List<int> sixteen) => {
  'foreground': Color(0xFF000000 | fg),
  'background': Color(0xFF000000 | bg),
  'cursor': Color(0xFF000000 | cursor),
  'selection': Color(selection),
  for (final (i, k) in termColorKeys.skip(4).indexed) k: Color(0xFF000000 | sixteen[i]),
};

const _solarized16 = [
  0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5, //
  0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3,
];

final builtInThemes = <AppTheme>[
  AppTheme(
    id: 'halyard-dark',
    name: 'Halyard 다크',
    brightness: Brightness.dark,
    ui: _darkSeeds,
    term: _fallbackTerm,
    builtIn: true,
  ),
  // Claude Code draws for a dark terminal unless told otherwise, so the
  // light theme keeps one.
  AppTheme(
    id: 'halyard-light',
    name: 'Halyard 라이트',
    brightness: Brightness.light,
    ui: _lightSeeds,
    term: _fallbackTerm,
    builtIn: true,
  ),
  // Orca's own colours (its app's dark and light CSS variables, and the
  // terminal themes it defaults to: Ghostty's dark style, Tango light).
  AppTheme(
    id: 'orca-dark',
    name: 'Orca 다크',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x0A0A0A,
      'panel': 0x171717,
      'panel2': 0x262626,
      // #ffffff12 over its panels, made opaque.
      'border': 0x232323,
      'text': 0xFAFAFA,
      'muted': 0xA1A1A1,
      'accent': 0xE5E5E5,
      'green': 0x86EFAC,
      'red': 0xFF6568,
      'amber': 0xF97316,
      'code': 0x1E1E1E,
      'select': 0x353535,
    }),
    term: _ansi(0xFFFFFF, 0x282C34, 0xFFFFFF, 0x805A7898, const [
      0x1D1F21, 0xCC6666, 0xB5BD68, 0xF0C674, 0x81A2BE, 0xB294BB, 0x8ABEB7, 0xC5C8C6, //
      0x666666, 0xD54E53, 0xB9CA4A, 0xE7C547, 0x7AA6DA, 0xC397D8, 0x70C0B1, 0xEAEAEA,
    ]),
  ),
  AppTheme(
    id: 'orca-light',
    name: 'Orca 라이트',
    brightness: Brightness.light,
    builtIn: true,
    ui: _hex({
      'bg': 0xFFFFFF,
      'panel': 0xFAFAFA,
      'panel2': 0xF5F5F5,
      'border': 0xE5E5E5,
      'text': 0x0A0A0A,
      'muted': 0x737373,
      'accent': 0x171717,
      'green': 0x15803D,
      'red': 0xE40014,
      'amber': 0xEA580C,
      'code': 0xF5F5F5,
      'select': 0xEAEAEA,
    }),
    term: _ansi(0x2E3434, 0xFFFFFF, 0x2E3434, 0x80ACCEF7, const [
      0x2E3436, 0xCC0000, 0x4E9A06, 0x8E7700, 0x3465A4, 0x75507B, 0x05727E, 0x6A6A6A, //
      0x555753, 0xEF2929, 0x1B7A1B, 0x6D5A00, 0x204A87, 0xAD7FA8, 0x034B50, 0x3D3D3D,
    ]),
  ),
  AppTheme(
    id: 'solarized-dark',
    name: 'Solarized Dark',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x002B36,
      'panel': 0x06323D,
      'panel2': 0x0A3A47,
      'border': 0x154754,
      'text': 0xC5CFCF,
      'muted': 0x839496,
      'accent': 0x268BD2,
      'green': 0x859900,
      'red': 0xDC322F,
      'amber': 0xB58900,
    }),
    term: _ansi(0x839496, 0x002B36, 0x93A1A1, 0x80586E75, _solarized16),
  ),
  AppTheme(
    id: 'solarized-light',
    name: 'Solarized Light',
    brightness: Brightness.light,
    builtIn: true,
    ui: _hex({
      'bg': 0xFDF6E3,
      'panel': 0xFFFCF4,
      'panel2': 0xEEE8D5,
      'border': 0xE0D9C3,
      'text': 0x073642,
      'muted': 0x657B83,
      'accent': 0x268BD2,
      'green': 0x5F7000,
      'red': 0xDC322F,
      'amber': 0x9A7400,
    }),
    term: _ansi(0x586E75, 0xFDF6E3, 0x586E75, 0x6093A1A1, _solarized16),
  ),
  AppTheme(
    id: 'dracula',
    name: 'Dracula',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x282A36,
      'panel': 0x21222C,
      'panel2': 0x343746,
      'border': 0x44475A,
      'text': 0xF8F8F2,
      'muted': 0xA9ACC4,
      'accent': 0xBD93F9,
      'green': 0x50FA7B,
      'red': 0xFF5555,
      'amber': 0xFFB86C,
    }),
    term: _ansi(0xF8F8F2, 0x282A36, 0xF8F8F2, 0x8044475A, const [
      0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2, //
      0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF,
    ]),
  ),
  AppTheme(
    id: 'nord',
    name: 'Nord',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x2E3440,
      'panel': 0x323946,
      'panel2': 0x3B4252,
      'border': 0x434C5E,
      'text': 0xECEFF4,
      'muted': 0xA3ACBE,
      'accent': 0x88C0D0,
      'green': 0xA3BE8C,
      'red': 0xBF616A,
      'amber': 0xEBCB8B,
    }),
    term: _ansi(0xD8DEE9, 0x2E3440, 0xD8DEE9, 0x80434C5E, const [
      0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0, //
      0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4,
    ]),
  ),
  AppTheme(
    id: 'gruvbox-dark',
    name: 'Gruvbox Dark',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x282828,
      'panel': 0x32302F,
      'panel2': 0x3C3836,
      'border': 0x504945,
      'text': 0xEBDBB2,
      'muted': 0xA89984,
      'accent': 0x83A598,
      'green': 0xB8BB26,
      'red': 0xFB4934,
      'amber': 0xFABD2F,
    }),
    term: _ansi(0xEBDBB2, 0x282828, 0xEBDBB2, 0x80504945, const [
      0x282828, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0xA89984, //
      0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2,
    ]),
  ),
  AppTheme(
    id: 'one-dark',
    name: 'One Dark',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x282C34,
      'panel': 0x21252B,
      'panel2': 0x2C313A,
      'border': 0x3E4451,
      'text': 0xDCDFE4,
      'muted': 0x9DA5B4,
      'accent': 0x61AFEF,
      'green': 0x98C379,
      'red': 0xE06C75,
      'amber': 0xE5C07B,
    }),
    term: _ansi(0xABB2BF, 0x282C34, 0x528BFF, 0x803E4451, const [
      0x282C34, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF, //
      0x5C6370, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xFFFFFF,
    ]),
  ),
  AppTheme(
    id: 'tokyo-night',
    name: 'Tokyo Night',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x1A1B26,
      'panel': 0x16161E,
      'panel2': 0x24283B,
      'border': 0x292E42,
      'text': 0xC0CAF5,
      'muted': 0x9AA5CE,
      'accent': 0x7AA2F7,
      'green': 0x9ECE6A,
      'red': 0xF7768E,
      'amber': 0xE0AF68,
    }),
    term: _ansi(0xC0CAF5, 0x1A1B26, 0xC0CAF5, 0x8033467C, const [
      0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6, //
      0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5,
    ]),
  ),
  AppTheme(
    id: 'catppuccin-mocha',
    name: 'Catppuccin Mocha',
    brightness: Brightness.dark,
    builtIn: true,
    ui: _hex({
      'bg': 0x1E1E2E,
      'panel': 0x181825,
      'panel2': 0x313244,
      'border': 0x45475A,
      'text': 0xCDD6F4,
      'muted': 0xA6ADC8,
      'accent': 0x89B4FA,
      'green': 0xA6E3A1,
      'red': 0xF38BA8,
      'amber': 0xFAB387,
    }),
    term: _ansi(0xCDD6F4, 0x1E1E2E, 0xF5E0DC, 0x80585B70, const [
      0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE, //
      0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8,
    ]),
  ),
  AppTheme(
    id: 'github-light',
    name: 'GitHub Light',
    brightness: Brightness.light,
    builtIn: true,
    ui: _hex({
      'bg': 0xF6F8FA,
      'panel': 0xFFFFFF,
      'panel2': 0xEAEEF2,
      'border': 0xD0D7DE,
      'text': 0x1F2328,
      'muted': 0x59636E,
      'accent': 0x0969DA,
      'green': 0x1A7F37,
      'red': 0xCF222E,
      'amber': 0x9A6700,
    }),
    term: _ansi(0x1F2328, 0xFFFFFF, 0x0969DA, 0x400969DA, const [
      0x24292F, 0xCF222E, 0x116329, 0x4D2D00, 0x0969DA, 0x8250DF, 0x1B7C83, 0x6E7781, //
      0x57606A, 0xA40E26, 0x1A7F37, 0x633C01, 0x218BFF, 0xA475F9, 0x3192AA, 0x8C959F,
    ]),
  ),
];

/// How the terminal draws its text.
class TerminalPrefs {
  const TerminalPrefs({
    this.fontFamily = monoFont,
    this.fontSize = 13,
    this.lineHeight = 1.2,
    this.cursor = TerminalCursorType.block,
    this.copyOnSelect = true,
    this.recentReplay = true,
  });

  /// A selection made with the mouse is copied at once, as iTerm does.
  final bool copyOnSelect;
  final bool recentReplay;

  final String fontFamily;
  final double fontSize;
  final double lineHeight;
  final TerminalCursorType cursor;

  static const minSize = 9.0, maxSize = 24.0;
  static const minHeight = 1.0, maxHeight = 1.8;

  TerminalStyle get style => TerminalStyle(
    fontSize: fontSize,
    height: lineHeight,
    fontFamily: fontFamily,
    fontFamilyFallback: [if (fontFamily != monoFont) monoFont, ...monoFallback],
  );

  TerminalPrefs copyWith({
    String? fontFamily,
    double? fontSize,
    double? lineHeight,
    TerminalCursorType? cursor,
    bool? copyOnSelect,
    bool? recentReplay,
  }) => TerminalPrefs(
    fontFamily: fontFamily ?? this.fontFamily,
    fontSize: fontSize ?? this.fontSize,
    lineHeight: lineHeight ?? this.lineHeight,
    cursor: cursor ?? this.cursor,
    copyOnSelect: copyOnSelect ?? this.copyOnSelect,
    recentReplay: recentReplay ?? this.recentReplay,
  );

  Map<String, dynamic> toJson() => {
    'fontFamily': fontFamily,
    'fontSize': fontSize,
    'lineHeight': lineHeight,
    'cursor': cursor.name,
    'copyOnSelect': copyOnSelect,
    'recentReplay': recentReplay,
  };

  factory TerminalPrefs.fromJson(Map<String, dynamic> j) {
    const d = TerminalPrefs();
    final family = j['fontFamily'];
    return TerminalPrefs(
      fontFamily: family is String && family.trim().isNotEmpty ? family.trim() : d.fontFamily,
      fontSize: ((j['fontSize'] as num?)?.toDouble() ?? d.fontSize).clamp(minSize, maxSize),
      lineHeight: ((j['lineHeight'] as num?)?.toDouble() ?? d.lineHeight).clamp(minHeight, maxHeight),
      cursor: TerminalCursorType.values.where((c) => c.name == j['cursor']).firstOrNull ?? d.cursor,
      copyOnSelect: j['copyOnSelect'] as bool? ?? d.copyOnSelect,
      recentReplay: j['recentReplay'] as bool? ?? d.recentReplay,
    );
  }
}

/// Monospaced fonts offered by name; any installed font can be typed in.
const terminalFonts = [
  (monoFont, 'JetBrains Mono (기본)'),
  ('SF Mono', 'SF Mono'),
  ('Menlo', 'Menlo'),
  ('Monaco', 'Monaco'),
  ('D2Coding', 'D2Coding'),
  ('Fira Code', 'Fira Code'),
  ('Cascadia Code', 'Cascadia Code'),
  ('Source Code Pro', 'Source Code Pro'),
  ('Consolas', 'Consolas'),
  ('Courier New', 'Courier New'),
];

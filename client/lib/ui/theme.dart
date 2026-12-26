// The app's look: a small set of color tokens (dark by default) and the
// Inter / JetBrains Mono type, shared by every screen.
import 'package:flutter/material.dart';

import '../core/models.dart';
import 'widgets.dart';

const uiFont = 'Inter';
const monoFont = 'JetBrainsMono';
// Inter has no Hangul; fall back to each platform's own Korean font.
// Claude Code draws with symbols (⏺ ⎿ ✻ ⏵ ✔ …) neither Inter nor
// JetBrains Mono has; the bundled Noto symbol fonts draw them as text
// before the system can pick a color emoji (macOS turns ⏺ into one).
const symbolFallback = ['NotoSansSymbols2', 'NotoSansSymbols'];
const fontFallback = [
  'Apple SD Gothic Neo',
  'Malgun Gothic',
  'Noto Sans KR',
  'Noto Sans CJK KR',
  ...symbolFallback,
  'sans-serif',
];
const monoFallback = [...symbolFallback, 'Menlo', 'Consolas', 'Apple SD Gothic Neo', 'Malgun Gothic', 'monospace'];

@immutable
class Palette extends ThemeExtension<Palette> {
  const Palette({
    required this.bg,
    required this.panel,
    required this.panel2,
    required this.border,
    required this.code,
    required this.text,
    required this.muted,
    required this.idle,
    required this.accent,
    required this.onAccent,
    required this.accentSoft,
    required this.accentLine,
    required this.green,
    required this.red,
    required this.redSoft,
    required this.amber,
    required this.amberSoft,
    required this.amberLine,
    required this.addBg,
    required this.delBg,
    required this.select,
    required this.hover,
  });

  final Color bg, panel, panel2, border, code, text, muted, idle;
  final Color accent, onAccent, accentSoft, accentLine;
  final Color green, red, redSoft, amber, amberSoft, amberLine;
  final Color addBg, delBg;

  /// The one selected or current row: opaque, and clearly stronger than
  /// [hover], so a hovered selected row keeps reading as selected.
  final Color select;

  /// The one hover fill: a translucent overlay (text at 7%) laid over any
  /// surface (bg, panel, panel2, [select], accentSoft, amberSoft) without
  /// replacing the row's own colour.
  final Color hover;

  /// The pressed (tap-down) fill, a step stronger than [hover].
  Color get pressed => text.withValues(alpha: 0.12);

  static const dark = Palette(
    bg: Color(0xFF0D0E10),
    panel: Color(0xFF131518),
    panel2: Color(0xFF1A1D21),
    border: Color(0xFF262A30),
    code: Color(0xFF0A0B0D),
    text: Color(0xFFE7E9EC),
    muted: Color(0xFF9AA1AB),
    idle: Color(0xFF6B727C),
    accent: Color(0xFF8AA4FF),
    onAccent: Color(0xFF0D0E10),
    accentSoft: Color(0x248AA4FF),
    accentLine: Color(0x598AA4FF),
    green: Color(0xFF4ADE80),
    red: Color(0xFFF87171),
    redSoft: Color(0x14F87171),
    amber: Color(0xFFF5B544),
    amberSoft: Color(0x14F5B544),
    amberLine: Color(0x59F5B544),
    addBg: Color(0x1F4ADE80),
    delBg: Color(0x1FF87171),
    select: Color(0xFF262B33),
    hover: Color(0x12E7E9EC),
  );

  static const light = Palette(
    bg: Color(0xFFF6F7F9),
    panel: Color(0xFFFFFFFF),
    panel2: Color(0xFFEEF0F3),
    border: Color(0xFFE1E4E9),
    code: Color(0xFFF2F4F7),
    text: Color(0xFF16181B),
    muted: Color(0xFF555C67),
    idle: Color(0xFF8A919B),
    accent: Color(0xFF3B5BDB),
    onAccent: Color(0xFFFFFFFF),
    accentSoft: Color(0x1A3B5BDB),
    accentLine: Color(0x593B5BDB),
    green: Color(0xFF15803D),
    red: Color(0xFFB91C1C),
    redSoft: Color(0x0FB91C1C),
    amber: Color(0xFFB45309),
    amberSoft: Color(0x0FB45309),
    amberLine: Color(0x59B45309),
    addBg: Color(0x1A15803D),
    delBg: Color(0x17B91C1C),
    select: Color(0xFFE2E7F3),
    hover: Color(0x1216181B),
  );

  static Palette of(BuildContext context) => Theme.of(context).extension<Palette>()!;

  /// Color for a session state.
  Color stateColor(String state) => switch (state) {
    SessionState.working => accent,
    SessionState.waiting => amber,
    SessionState.idle => green,
    SessionState.starting => accent,
    SessionState.fresh => muted,
    _ => idle,
  };

  @override
  Palette copyWith() => this;

  @override
  Palette lerp(ThemeExtension<Palette>? other, double t) => t < 0.5 ? this : (other as Palette? ?? this);
}

TextStyle mono(BuildContext context, {double size = 12, Color? color, FontWeight? weight}) => TextStyle(
  fontFamily: monoFont,
  fontFamilyFallback: monoFallback,
  fontSize: size,
  height: 1.5,
  color: color ?? Palette.of(context).text,
  fontWeight: weight,
);

/// Height every button, select and icon button shares, so a row of
/// controls lines up. Dense rows (sidebar, tabs) use [smallControlHeight].
double get controlHeight => isDesktop ? 28 : 40;
double get smallControlHeight => isDesktop ? 22 : 32;

/// A single-line list row: sidebar sessions, shell rows, shell tabs,
/// inspector one-liners. On a phone tight enough to see a list at once,
/// still a finger's height.
double get rowHeight => isDesktop ? 26 : 32;

/// A row that heads a group and holds its own buttons: the sidebar's
/// project rows.
double get groupRowHeight => isDesktop ? 28 : 34;

/// Every popup menu item and menu-bar item.
double get menuItemHeight => isDesktop ? 32 : kMinInteractiveDimension;

/// Every row and row-level hover fill: list rows, fold headers, menu item
/// hover, palette rows, shell tabs.
const rowRadius = BorderRadius.all(Radius.circular(6));

/// Horizontal padding inside a row.
const rowInset = 6.0;

/// Tooltips on icon-only buttons, pills and marks.
const tooltipWait = Duration(milliseconds: 400);

/// Tooltips on rows, tabs and fold headers (a truncated title, or what a
/// click does).
const rowTooltipWait = Duration(milliseconds: 500);

/// A fold chevron's turn and a hover chevron's fade.
const foldDuration = Duration(milliseconds: 120);

final _themes = Expando<ThemeData>();

/// The app theme for a palette, made once per palette.
ThemeData themeFor(Brightness b, Palette p) => _themes[p] ??= buildTheme(b, palette: p);

ThemeData buildTheme(Brightness b, {Palette? palette}) {
  final p = palette ?? (b == Brightness.dark ? Palette.dark : Palette.light);
  final scheme = ColorScheme(
    brightness: b,
    primary: p.accent,
    onPrimary: p.onAccent,
    secondary: p.accent,
    onSecondary: p.onAccent,
    secondaryContainer: p.accentSoft,
    onSecondaryContainer: p.accent,
    error: p.red,
    onError: p.onAccent,
    surface: p.panel,
    onSurface: p.text,
    onSurfaceVariant: p.muted,
    outline: p.border,
    outlineVariant: p.border,
    surfaceContainerLowest: p.bg,
    surfaceContainerLow: p.panel,
    surfaceContainer: p.panel,
    surfaceContainerHigh: p.panel2,
    surfaceContainerHighest: p.panel2,
    tertiary: p.amber,
    onTertiary: p.onAccent,
  );
  final base = ThemeData(useMaterial3: true, colorScheme: scheme, brightness: b);
  final text = base.textTheme.apply(
    fontFamily: uiFont,
    fontFamilyFallback: fontFallback,
    bodyColor: p.text,
    displayColor: p.text,
  );
  final radius = BorderRadius.circular(8);
  final desktop = isDesktop;
  final menuShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(8),
    side: BorderSide(color: p.border),
  );
  return base.copyWith(
    extensions: [p],
    // A desktop app: no ink ripples or page slides, denser controls.
    splashFactory: desktop ? NoSplash.splashFactory : null,
    highlightColor: p.pressed,
    hoverColor: p.hover,
    focusColor: p.accentSoft,
    visualDensity: desktop ? VisualDensity.compact : VisualDensity.standard,
    materialTapTargetSize: desktop ? MaterialTapTargetSize.shrinkWrap : null,
    pageTransitionsTheme: desktop
        ? const PageTransitionsTheme(
            builders: {
              TargetPlatform.macOS: _NoTransition(),
              TargetPlatform.windows: _NoTransition(),
              TargetPlatform.linux: _NoTransition(),
            },
          )
        : null,
    menuTheme: MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(p.panel),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(menuShape),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 4)),
        elevation: const WidgetStatePropertyAll(8),
      ),
    ),
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size(200, menuItemHeight)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        textStyle: const WidgetStatePropertyAll(TextStyle(fontFamily: uiFont, fontSize: 13)),
        foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled) ? p.idle : p.text),
        overlayColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.pressed)
              ? p.pressed
              : (s.contains(WidgetState.hovered) || s.contains(WidgetState.focused))
              ? p.hover
              : null,
        ),
        shape: const WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: rowRadius)),
      ),
    ),
    scaffoldBackgroundColor: p.bg,
    canvasColor: p.bg,
    textTheme: text.copyWith(
      bodyMedium: text.bodyMedium?.copyWith(fontSize: 13, height: 1.5),
      bodyLarge: text.bodyLarge?.copyWith(fontSize: 14, height: 1.5),
      bodySmall: text.bodySmall?.copyWith(fontSize: 12, color: p.muted),
      titleMedium: text.titleMedium?.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
      titleSmall: text.titleSmall?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
      labelSmall: text.labelSmall?.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.6,
        color: p.muted,
      ),
    ),
    dividerTheme: DividerThemeData(color: p.border, space: 1, thickness: 1),
    // Selected text reads as selected: the accent, clearly visible on both themes.
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: p.accent,
      selectionColor: p.accent.withValues(alpha: 0.4),
      selectionHandleColor: p.accent,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: p.panel,
      foregroundColor: p.text,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      shape: Border(bottom: BorderSide(color: p.border)),
      titleTextStyle: text.titleMedium?.copyWith(fontSize: 15, fontWeight: FontWeight.w600, color: p.text),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: p.border),
      ),
      titleTextStyle: text.titleMedium?.copyWith(fontSize: 15, fontWeight: FontWeight.w600, color: p.text),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.panel,
      surfaceTintColor: Colors.transparent,
      menuPadding: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: p.border),
      ),
      textStyle: TextStyle(fontFamily: uiFont, fontFamilyFallback: fontFallback, fontSize: 13, color: p.text),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (s) => TextStyle(
          fontFamily: uiFont,
          fontFamilyFallback: fontFallback,
          fontSize: 13,
          color: s.contains(WidgetState.disabled) ? p.idle : p.text,
        ),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(backgroundColor: p.panel, surfaceTintColor: Colors.transparent),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.panel2,
      actionTextColor: p.accent,
      disabledActionTextColor: p.muted,
      contentTextStyle: TextStyle(color: p.text, fontFamily: uiFont),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: p.border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: p.bg,
      // A one-line field (14px text, 1.5 line height) is as tall as a
      // button next to it.
      visualDensity: VisualDensity.standard,
      contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: (controlHeight - 21) / 2),
      prefixIconConstraints: BoxConstraints(minWidth: 32, minHeight: controlHeight),
      suffixIconConstraints: BoxConstraints(minWidth: 32, minHeight: controlHeight),
      border: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: p.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: p.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: p.accent),
      ),
      labelStyle: TextStyle(color: p.muted, fontSize: 12),
      hintStyle: TextStyle(color: p.muted),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        // Sizes are exact: the density shrink would make them differ.
        visualDensity: VisualDensity.standard,
        backgroundColor: p.accent,
        foregroundColor: p.onAccent,
        minimumSize: Size(0, controlHeight),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: const TextStyle(
          fontFamily: uiFont,
          fontFamilyFallback: fontFallback,
          fontWeight: FontWeight.w600,
          fontSize: 13,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        // Sizes are exact: the density shrink would make them differ.
        visualDensity: VisualDensity.standard,
        foregroundColor: p.text,
        side: BorderSide(color: p.border),
        minimumSize: Size(0, controlHeight),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: const TextStyle(fontFamily: uiFont, fontFamilyFallback: fontFallback, fontSize: 13),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        // Sizes are exact: the density shrink would make them differ.
        visualDensity: VisualDensity.standard,
        foregroundColor: p.muted,
        minimumSize: Size(0, controlHeight),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: const TextStyle(fontFamily: uiFont, fontFamilyFallback: fontFallback, fontSize: 13),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        visualDensity: VisualDensity.standard,
        foregroundColor: p.muted,
        hoverColor: p.hover,
        highlightColor: p.pressed,
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: p.panel2,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: p.border),
      ),
      textStyle: TextStyle(color: p.text, fontSize: 12, fontFamily: uiFont),
      waitDuration: tooltipWait,
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.selected) ? p.accent : Colors.transparent,
      ),
      checkColor: WidgetStatePropertyAll(p.onAccent),
      side: BorderSide(color: p.muted),
    ),
    // A picked chip: a soft accent fill with an accent edge and label, so
    // the label reads on it (the default filled it with the accent itself).
    chipTheme: ChipThemeData(
      color: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.accentSoft : p.panel),
      side: WidgetStateBorderSide.resolveWith(
        (s) => BorderSide(color: s.contains(WidgetState.selected) ? p.accent : p.border),
      ),
      labelStyle: TextStyle(
        fontFamily: uiFont,
        fontSize: 12.5,
        color: WidgetStateColor.resolveWith((s) => s.contains(WidgetState.selected) ? p.accent : p.text),
      ),
      checkmarkColor: p.accent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        // Its height is a fixed 40 less 4 per density step: -3 gives 28.
        visualDensity: VisualDensity(vertical: (controlHeight - 40) / 4),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        textStyle: const TextStyle(fontFamily: uiFont, fontSize: 13),
        selectedBackgroundColor: p.accentSoft,
        selectedForegroundColor: p.accent,
        foregroundColor: p.text,
        side: BorderSide(color: p.border),
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.onAccent : p.muted),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? p.accent : p.panel2),
      trackOutlineColor: WidgetStatePropertyAll(p.border),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: p.accent, linearTrackColor: p.panel2),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(p.border),
      thickness: const WidgetStatePropertyAll(6),
    ),
    listTileTheme: ListTileThemeData(dense: true, iconColor: p.muted, textColor: p.text),
  );
}

class _NoTransition extends PageTransitionsBuilder {
  const _NoTransition();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

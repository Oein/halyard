import 'package:flutter/material.dart';

import 'state/app_state.dart';
import 'ui/home_screen.dart';
import 'ui/pair_screen.dart';

/// Gives widgets access to the app state.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

class RemoteClApp extends StatelessWidget {
  const RemoteClApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: state,
      child: MaterialApp(
        title: 'remote-cl',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light),
        darkTheme: buildTheme(Brightness.dark),
        home: const _Root(),
      ),
    );
  }
}

class _Root extends StatelessWidget {
  const _Root();

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final conn = app.conn;
    if (conn == null) return const PairScreen(first: true);
    return HomeScreen(key: ValueKey(conn), conn: conn);
  }
}

const monoFamily = 'monospace';
const monoFallback = ['Menlo', 'SF Mono', 'Consolas', 'Cascadia Mono', 'DejaVu Sans Mono', 'Courier New'];

TextStyle monoStyle(BuildContext context, {double? size, Color? color}) => TextStyle(
  fontFamily: monoFamily,
  fontFamilyFallback: monoFallback,
  fontSize: size ?? 12.5,
  height: 1.35,
  color: color,
);

ThemeData buildTheme(Brightness b) {
  final scheme = ColorScheme.fromSeed(seedColor: const Color(0xFFB4532A), brightness: b);
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    visualDensity: VisualDensity.standard,
    appBarTheme: AppBarTheme(backgroundColor: scheme.surface, scrolledUnderElevation: 0, centerTitle: false),
    dividerTheme: DividerThemeData(color: scheme.outlineVariant.withValues(alpha: 0.6), space: 1),
    listTileTheme: const ListTileThemeData(dense: true, contentPadding: EdgeInsets.symmetric(horizontal: 12)),
    inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder()),
  );
}

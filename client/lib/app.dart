import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'state/app_state.dart';
import 'ui/desktop_chrome.dart';
import 'ui/home_screen.dart';
import 'ui/pair_screen.dart';
import 'ui/theme.dart';

/// Gives widgets access to the app state.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static AppState? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()?.notifier;
  static AppState read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

class RemoteClApp extends StatelessWidget {
  const RemoteClApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      state: state,
      child: ListenableBuilder(
        listenable: state,
        builder: (context, _) => MaterialApp(
          title: 'Halyard',
          debugShowCheckedModeBanner: false,
          theme: themeFor(Brightness.light, state.lightTheme.palette),
          darkTheme: themeFor(Brightness.dark, state.darkTheme.palette),
          showPerformanceOverlay: state.performanceOverlay,
          themeMode: state.themeMode,
          builder: (context, child) => desktopFrame(
            // ⌘⇧= is what "⌘+" means on most keyboards; the menu's ⌘= covers
            // the rest, and the numeric keypad works too.
            CallbackShortcuts(
              bindings: {
                for (final shift in [false, true]) mod(LogicalKeyboardKey.equal, shift: shift): () => state.stepZoom(1),
                mod(LogicalKeyboardKey.numpadAdd): () => state.stepZoom(1),
                mod(LogicalKeyboardKey.minus): () => state.stepZoom(-1),
                mod(LogicalKeyboardKey.numpadSubtract): () => state.stepZoom(-1),
                mod(LogicalKeyboardKey.digit0): () => state.stepZoom(0),
              },
              child: Zoom(zoom: state.zoom, child: child!),
            ),
          ),
          home: const _Root(),
        ),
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

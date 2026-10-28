import 'package:flutter/material.dart';

import 'state/app_state.dart';
import 'ui/desktop_chrome.dart';
import 'ui/home_screen.dart';
import 'ui/pair_screen.dart';
import 'ui/theme.dart';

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
      child: ListenableBuilder(
        listenable: state,
        builder: (context, _) => MaterialApp(
          title: 'remote-cl',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          themeMode: state.themeMode,
          builder: (context, child) => desktopFrame(child!),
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

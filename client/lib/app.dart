import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'state/app_state.dart';
import 'state/local_server.dart';
import 'state/notices.dart';
import 'ui/desktop_chrome.dart';
import 'ui/home_screen.dart';
import 'ui/pair_screen.dart';
import 'ui/system_bars.dart';
import 'ui/theme.dart';
import 'ui/update.dart';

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
              child: SystemBars(
                child: NoticeScope(store: state.notices, child: Zoom(zoom: state.zoom, child: child!)),
              ),
            ),
          ),
          home: const UpdateAnnouncer(child: _Root()),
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
    if (conn == null) {
      // A desktop app opened for the first time starts on this computer's
      // own sailboat; pairing another server is for later, from the menu.
      if (LocalServer.supported && app.servers.isEmpty) return const _StartLocal();
      return const PairScreen(first: true);
    }
    return HomeScreen(key: ValueKey(conn), conn: conn);
  }
}

/// Starts the sailboat bundled with the app and connects to it; the pairing
/// screen, with what went wrong, if it cannot.
class _StartLocal extends StatefulWidget {
  const _StartLocal();

  @override
  State<_StartLocal> createState() => _StartLocalState();
}

class _StartLocalState extends State<_StartLocal> {
  String? _error;

  @override
  void initState() {
    super.initState();
    AppScope.read(context).useLocal().catchError((Object e) {
      if (mounted) setState(() => _error = '$e');
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) return PairScreen(first: true, error: _error);
    final t = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('${LocalServer.thisComputer}에서 Sailboat를 시작하는 중…', style: t.textTheme.bodyLarge),
          ],
        ),
      ),
    );
  }
}

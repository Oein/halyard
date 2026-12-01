// The app in the menu bar (macOS) or the notification area (Windows):
// closing the window hides it there and the app keeps running, so
// sessions go on and their notifications still come; the icon's menu
// opens it again, opens a session that needs an answer or is working,
// or quits it.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../core/models.dart';
import '../state/app_state.dart';

class AppTray with TrayListener, WindowListener {
  AppTray._();
  static final instance = AppTray._();

  static bool get supported => !kIsWeb && (Platform.isMacOS || Platform.isWindows);

  AppState? _app;
  String _shown = '';

  Future<void> init(AppState app) async {
    if (!supported || _app != null) return;
    _app = app;
    try {
      await trayManager.setIcon(
        Platform.isWindows ? 'assets/tray/tray_win.ico' : 'assets/tray/tray_mac.png',
        // Black on transparent: macOS draws it in the menu bar's colour.
        isTemplate: true,
      );
      await trayManager.setToolTip('Halyard');
    } catch (e) {
      debugPrint('tray: $e');
      return;
    }
    trayManager.addListener(this);
    windowManager.addListener(this);
    await windowManager.setPreventClose(app.keepInTray);
    app.addListener(_changed);
    _changed();
  }

  /// The app changed: the window's close button follows the setting, and
  /// the menu the sessions (built again only when what it shows changed).
  void _changed() {
    final app = _app;
    if (app == null) return;
    unawaited(windowManager.setPreventClose(app.keepInTray));
    final conn = app.conn;
    // A session's state changes reach the app through its connection.
    if (conn != null && !_watched.contains(conn)) {
      _watched.add(conn);
      conn.addListener(_changed);
    }
    final items = menuItems(conn?.profile.serverId, conn?.sessions.values ?? const []);
    final key = items.map((i) => '${i.key}:${i.label}').join('\n');
    if (key == _shown) return;
    _shown = key;
    unawaited(trayManager.setContextMenu(Menu(items: items)).catchError((Object e) => debugPrint('tray: $e')));
  }

  final _watched = <Object>{};

  /// The menu: open the app, the sessions waiting for an answer and those
  /// working (a few of each), quit.
  static List<MenuItem> menuItems(String? serverId, Iterable<SessionInfo> sessions) {
    String title(SessionInfo s) => s.title.trim().isEmpty ? '제목 없음' : s.title.trim();
    final live = sessions.where((s) => !s.archived).toList()
      ..sort((a, b) => (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0)));
    final waiting = live.where((s) => s.state == SessionState.waiting).take(5).toList();
    final working = live.where((s) => s.state == SessionState.working).take(5).toList();
    MenuItem session(SessionInfo s, String what) =>
        MenuItem(key: 'session:${serverId ?? ''}|${s.id}', label: '${title(s)} · $what');
    return [
      MenuItem(key: 'open', label: 'Halyard 열기'),
      if (waiting.isNotEmpty || working.isNotEmpty) MenuItem.separator(),
      for (final s in waiting) session(s, '응답 필요'),
      for (final s in working) session(s, '작업 중'),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'Halyard 종료'),
    ];
  }

  Future<void> show() async {
    if (Platform.isMacOS) await windowManager.setSkipTaskbar(false);
    await windowManager.show();
    await windowManager.focus();
  }

  @override
  void onWindowClose() async {
    // The close button: hidden to the tray when the setting says so (the
    // window manager only asks when it does).
    if (_app?.keepInTray ?? false) {
      await windowManager.hide();
      if (Platform.isMacOS) await windowManager.setSkipTaskbar(true);
    } else {
      await windowManager.destroy();
    }
  }

  @override
  void onTrayIconMouseDown() {
    // macOS opens a menu bar item's menu on a click; Windows opens the app.
    if (Platform.isMacOS) {
      unawaited(trayManager.popUpContextMenu());
    } else {
      unawaited(show());
    }
  }

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem item) async {
    final key = item.key ?? '';
    if (key == 'open') {
      await show();
    } else if (key.startsWith('session:')) {
      await show();
      _app?.openFromNotification(key.substring('session:'.length));
    } else if (key == 'quit') {
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    }
  }
}

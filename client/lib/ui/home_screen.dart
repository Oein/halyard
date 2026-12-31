import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../app.dart';
import '../state/app_state.dart';
import '../core/dial.dart';
import '../core/models.dart';
import '../data/storage.dart';
import '../platform/app_version.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'add_project_dialog.dart';
import 'agent_icon.dart';
import 'desktop_chrome.dart';
import 'inspector.dart';
import 'pair_screen.dart';
import 'panel_swipe.dart';
import 'ports_screen.dart';
import 'sailfile_dialog.dart';
import 'palette.dart';
import 'session_view.dart';
import 'settings_screen.dart';
import 'notification_center.dart';
import '../state/notices.dart';
import 'share_server.dart';
import 'shells.dart';
import 'sidebar.dart';
import 'split_layout.dart';
import 'terminal_screen.dart';
import 'theme.dart';
import 'widgets.dart';

const _wide = 840.0; // phones and tablets: sidebar beside the session from here
// The session's least width beside the inspector, and the inspector's.
// The inspector gives way (down to its least) before it is hidden, so its
// button always shows it where there is any room; it used to need the
// session's comfortable 620px beside its full width, and vanished when
// the sidebar or the inspector had been made wide.
const _minCenter = 380.0;
const _minInspector = 220.0;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final PaneLayout _layout = (conn.layout ??= PaneLayout()) as PaneLayout;
  String? get _selected => _layout.focused.selected;
  List<String> get _tabs => _layout.tabs;
  String? _phoneOpen; // the session pushed full-screen on a phone
  Route<void>? _phoneRoute; // and its page
  // Kept by the app and the connection rather than here, since this
  // screen goes away while another server is shown.
  bool get _inspector => AppScope.read(context).inspectorOpen;
  set _inspector(bool v) => AppScope.read(context).setPanels(inspector: v);
  bool get _sidebar => AppScope.read(context).sidebarOpen;
  set _sidebar(bool v) => AppScope.read(context).setPanels(sidebar: v);
  late final Set<String> _terminals = conn.memory.putIfAbsent('terminals', () => <String>{}) as Set<String>;
  StreamSubscription<PermissionRequest>? _alerts;
  StreamSubscription<String>? _resolved;

  ServerConn get conn => widget.conn;

  @override
  void initState() {
    super.initState();
    _alerts = conn.alerts.listen(_onAlert);
    _resolved = conn.resolved.listen((id) {
      _app?.notices.remove((conn.profile.serverId, id));
    });
    HardwareKeyboard.instance.addHandler(_onKey);
    // Opened for another server (from the server menu, whose closing hands
    // the focus back to where it was, gone with the old screen): the
    // input takes it once the menu is out of the way.
    if (isDesktop) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _focusRequest++);
        });
        WidgetsBinding.instance.scheduleFrame();
      });
    }
  }

  AppState? _app;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_app != null) return;
    // A notification clicked: its session opens here once this server's
    // sessions are in.
    _app = AppScope.read(context)..openRequest.addListener(_takeOpenRequest);
    conn.addListener(_takeOpenRequest);
    conn.addListener(_onConn);
    _takeOpenRequest();
  }

  void _takeOpenRequest() {
    final app = _app, r = app?.openRequest.value;
    if (app == null || r == null || !mounted) return;
    final (serverId, id) = r;
    if (serverId != conn.profile.serverId || !conn.sessions.containsKey(id)) return;
    app.openRequest.value = null;
    // After the frame: this can run while the connection notifies.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final open = _phoneRoute;
      if (!_isWide && _phoneOpen == id && open != null) {
        // Open already: only what is on top of it goes.
        Navigator.of(context).popUntil((route) => route == open);
        return;
      }
      // Back to the sessions from whatever was on top, then the session.
      Navigator.of(context).popUntil((route) => route.isFirst);
      _open(id);
    });
    // Nothing may have changed on screen to bring that frame (the app in
    // front, this server already chosen), and the click would wait for an
    // unrelated repaint.
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  void dispose() {
    _app?.openRequest.removeListener(_takeOpenRequest);
    conn.removeListener(_takeOpenRequest);
    conn.removeListener(_onConn);
    HardwareKeyboard.instance.removeHandler(_onKey);
    _alerts?.cancel();
    _resolved?.cancel();
    super.dispose();
  }

  /// Desktop builds always use the desktop layout. A phone in landscape
  /// is wide enough but too short for it (a title bar, tabs and the
  /// keyboard leave the session no room): only tablets get it.
  bool get _isWide {
    if (isDesktop) return true;
    final size = MediaQuery.sizeOf(context);
    return size.width >= _wide && size.shortestSide >= 600;
  }

  /// True unless a dialog or another page is on top.
  bool get _top => mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  // Windows and Linux: menu shortcuts work wherever the focus is. The
  // macOS menu bar handles its own, all but the [Command.keyOnly] ones.
  bool _onKey(KeyEvent e) {
    if (!_top) return false;
    final kb = HardwareKeyboard.instance;
    if (e is! KeyUpEvent && e.logicalKey == LogicalKeyboardKey.tab && kb.isControlPressed && !kb.isMetaPressed) {
      _cycleTab(kb.isShiftPressed ? -1 : 1);
      return true;
    }
    // The Mac's menu bar runs them; a browser has no such menu, on a Mac or not.
    if (isMac && !kIsWeb) return false;
    return dispatchShortcut(_menus(), e);
  }

  VoidCallback _cmd(VoidCallback fn) => () {
    if (_top) fn();
  };

  SessionController? get _ctl => _selected == null ? null : conn.controller(_selected!);

  /// The app's menus, with the shortcuts the user set.
  List<CommandMenu> _menus() => bindKeys(_ownMenus(), AppScope.read(context).keybindings);

  /// The app's menus with their own shortcuts.
  List<CommandMenu> _ownMenus() {
    final ctl = _ctl;
    final info = _selected == null ? null : conn.sessions[_selected];
    final running = info?.running ?? false;
    final app = AppScope.read(context);
    return [
      CommandMenu('파일', [
        Command(
          '새 세션',
          id: 'session.new',
          shortcut: mod(LogicalKeyboardKey.keyN),
          onSelected: _cmd(() => _newSession(null)),
        ),
        Command(
          '새 임시 세션',
          id: 'session.newScratch',
          shortcut: mod(LogicalKeyboardKey.keyN, shift: true),
          onSelected: _cmd(() => _newSession(null, scratch: true)),
        ),
        Command('프로젝트 추가…', id: 'project.add', shortcut: mod(LogicalKeyboardKey.keyO), onSelected: _cmd(_addProject)),
        null,
        Command(
          '탭 닫기',
          id: 'tab.close',
          shortcut: mod(LogicalKeyboardKey.keyW),
          onSelected: _selected == null ? null : _cmd(() => _close(_selected!)),
        ),
        if (!isMac || kIsWeb) ...[
          null,
          Command('설정…', id: 'app.settings', shortcut: mod(LogicalKeyboardKey.comma), onSelected: _cmd(_settings)),
          null,
          Command('종료', id: 'app.quit', onSelected: () => windowManager.close()),
        ],
      ]),
      CommandMenu('보기', [
        Command('명령 팔레트…', id: 'app.palette', shortcut: mod(LogicalKeyboardKey.keyK), onSelected: _cmd(_palette)),
        null,
        Command(
          _sidebar ? '사이드바 숨기기' : '사이드바 보기',
          id: 'view.sidebar',
          shortcut: mod(LogicalKeyboardKey.keyB),
          onSelected: _cmd(() => setState(() => _sidebar = !_sidebar)),
        ),
        Command(
          app.compactHeader ? '세션 헤더 자세히' : '세션 헤더 간단히',
          id: 'view.compactHeader',
          onSelected: _cmd(() => app.setCompactHeader(!app.compactHeader)),
        ),
        Command(
          _inspector ? '정보 패널 숨기기' : '정보 패널 보기',
          id: 'view.inspector',
          shortcut: mod(LogicalKeyboardKey.keyI),
          onSelected: _cmd(() => setState(() => _inspector = !_inspector)),
        ),
        Command(
          '터미널',
          id: 'shell.open',
          shortcut: mod(LogicalKeyboardKey.backquote),
          onSelected: _selected == null ? null : _cmd(() => _openShell(_selected!)),
        ),
        Command(
          _selected != null && app.terminalView(_selected!) ? '채팅으로 보기' : '터미널로 보기',
          id: 'view.terminal',
          shortcut: mod(LogicalKeyboardKey.keyJ),
          onSelected: _selected == null
              ? null
              : _cmd(() {
                  final id = _selected!;
                  final on = !app.terminalView(id);
                  app.setTerminalView(id, on);
                }),
        ),
        null,
        // Ctrl+Tab on every platform, as in browsers, through all the
        // panes; _onKey takes the keys, so a terminal or text field does
        // not get them first.
        Command(
          '다음 탭',
          id: 'tab.next',
          shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true),
          keyOnly: true,
          onSelected: _layout.tabs.length > 1 ? _cmd(() => _cycleTab(1)) : null,
        ),
        Command(
          '이전 탭',
          id: 'tab.previous',
          shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true),
          keyOnly: true,
          onSelected: _layout.tabs.length > 1 ? _cmd(() => _cycleTab(-1)) : null,
        ),
        null,
        Command(
          '오른쪽으로 분할',
          id: 'pane.splitRight',
          shortcut: mod(LogicalKeyboardKey.backslash),
          onSelected: _cmd(() => _split(SplitSide.right)),
        ),
        Command(
          '아래로 분할',
          id: 'pane.splitDown',
          shortcut: mod(LogicalKeyboardKey.backslash, shift: true),
          onSelected: _cmd(() => _split(SplitSide.down)),
        ),
        Command(
          '다음 영역',
          id: 'pane.next',
          shortcut: mod(LogicalKeyboardKey.bracketRight, alt: true),
          onSelected: _layout.isSplit ? _cmd(() => setState(() => _layout.focusNext(1))) : null,
        ),
        Command(
          '이전 영역',
          id: 'pane.previous',
          shortcut: mod(LogicalKeyboardKey.bracketLeft, alt: true),
          onSelected: _layout.isSplit ? _cmd(() => setState(() => _layout.focusNext(-1))) : null,
        ),
        Command(
          '영역 닫기',
          id: 'pane.close',
          onSelected: _layout.isSplit ? _cmd(() => _closeGroup(_layout.focused)) : null,
        ),
        null,
        Command('확대', id: 'view.zoomIn', shortcut: mod(LogicalKeyboardKey.equal), onSelected: () => app.stepZoom(1)),
        Command('축소', id: 'view.zoomOut', shortcut: mod(LogicalKeyboardKey.minus), onSelected: () => app.stepZoom(-1)),
        Command(
          '실제 크기',
          id: 'view.zoomReset',
          shortcut: mod(LogicalKeyboardKey.digit0),
          onSelected: app.zoom == 1 ? null : () => app.stepZoom(0),
        ),
        null,
        CommandMenu('테마', [
          Command('다크', id: 'theme.dark', onSelected: () => app.setThemeMode(ThemeMode.dark)),
          Command('라이트', id: 'theme.light', onSelected: () => app.setThemeMode(ThemeMode.light)),
          Command('시스템 설정 따르기', id: 'theme.system', onSelected: () => app.setThemeMode(ThemeMode.system)),
        ]),
      ]),
      CommandMenu('세션', [
        Command(
          '중단',
          id: 'session.interrupt',
          onSelected: info?.state == SessionState.working ? _cmd(() => guard(context, ctl!.interrupt)) : null,
        ),
        CommandMenu('권한 모드', [
          for (final m in PermissionMode.regular)
            Command(
              PermissionMode.label(m),
              id: 'mode.$m',
              checked: info?.permissionMode == m,
              onSelected: running ? _cmd(() => guard(context, () => ctl!.setMode(m))) : null,
            ),
          null,
          Command(
            '권한 건너뛰기 (bypass)…',
            id: 'mode.bypassPermissions',
            checked: info?.permissionMode == PermissionMode.bypass,
            danger: true,
            onSelected: running ? _cmd(() => _bypass(ctl!)) : null,
          ),
        ]),
        null,
        Command(
          '이름 바꾸기…',
          id: 'session.rename',
          shortcut: const SingleActivator(LogicalKeyboardKey.f2),
          onSelected: ctl == null ? null : _cmd(() => _rename(ctl)),
        ),
        if (running)
          Command(
            '${agentName(conn, ctl?.info?.agent, short: true)} 멈추기',
            id: 'session.stopOrResume',
            onSelected: _cmd(() => guard(context, ctl!.kill)),
          )
        else
          Command(
            '재개',
            id: 'session.stopOrResume',
            onSelected: ctl == null ? null : _cmd(() => guard(context, ctl.resume)),
          ),
        null,
        Command('삭제…', id: 'session.delete', danger: true, onSelected: ctl == null ? null : _cmd(() => _delete(ctl))),
      ]),
      CommandMenu('도움말', [Command('Halyard 정보', id: 'app.about', onSelected: _cmd(_about))]),
    ];
  }

  void _onAlert(PermissionRequest r) {
    if (!mounted ||
        _layout.visible.contains(r.sessionId) ||
        r.sessionId == _phoneOpen ||
        muteActive(_app?.muteUntil ?? 0) ||
        conn.doNotDisturbForSession(r.sessionId)) {
      return;
    }
    final s = conn.sessions[r.sessionId];
    final app = AppScope.read(context);
    final serverId = conn.profile.serverId;
    app.notices.add(
      AppNotice(
        '${s?.title ?? '세션'}에서 응답을 기다립니다',
        title: s?.title ?? '세션',
        status: '응답을 기다립니다',
        kind: NoticeKind.permission,
        group: '$serverId|${r.sessionId}',
        actionLabel: '열기',
        onAction: () => app.openFromNotification('$serverId|${r.sessionId}'),
      ),
      key: (serverId, r.requestId),
    );
  }

  /// Opens the session last shown for this server once it is known, and
  /// remembers which one is shown from then on.
  void _restore() {
    if (!_isWide) return;
    if (!conn.restored) {
      final last = conn.profile.lastSession;
      if (_layout.tabs.isNotEmpty) {
        conn.restored = true;
      } else if (last != null && conn.sessions.containsKey(last)) {
        _layout.open(last);
        conn.restored = true;
      } else if (conn.connected) {
        // The sessions are in by then; it was deleted, or there is none.
        // A guest given one session came for that one.
        if (conn.isGuest && conn.sessions.length == 1) _layout.open(conn.sessions.keys.first);
        conn.restored = true;
      }
      return;
    }
    final shown = _selected;
    if (shown != null && shown != conn.profile.lastSession) {
      WidgetsBinding.instance.addPostFrameCallback((_) => conn.rememberSession(shown));
    }
  }

  /// Shows session [id]: in the panes, or full-screen on a phone ([instant]:
  /// without sliding in, for the session the wide layout showed).
  void _open(String id, {bool instant = false}) {
    if (_isWide) {
      setState(() => _layout.open(id));
    } else {
      _phoneOpen = id;
      Widget page(BuildContext _) => SessionScreen(conn: conn, sessionId: id, onOpenSession: _open);
      final route = _phoneRoute = instant ? _InstantRoute<void>(builder: page) : MaterialPageRoute<void>(builder: page);
      Navigator.push(context, route).whenComplete(() {
        // Another session can be open by now (from a notification).
        if (_phoneRoute == route) _phoneOpen = _phoneRoute = null;
        // Not when it went on in the panes (the layout turned wide).
        if (!_layout.tabs.contains(id)) _discardIfFresh(id);
      });
    }
  }

  // A session nobody has talked to yet leaves no trace once its tab closes.
  void _discardIfFresh(String id) {
    if (conn.sessions[id]?.fresh ?? false) unawaited(conn.call('session.delete', {'id': id}).catchError((_) {}));
  }

  void _close(String id) {
    setState(() {
      _layout.close(id);
      _terminals.remove(id);
      _discardIfFresh(id);
      _pages.remove(id)?.dispose();
    });
  }

  /// Pages open as tabs (`web:<n>`), kept across server switches.
  late final Map<String, BrowserPage> _pages =
      conn.memory.putIfAbsent('pages', () => <String, BrowserPage>{}) as Map<String, BrowserPage>;

  /// Whether tab [id] still has something to show: a session, a page, a
  /// running shell.
  bool _tabAlive(String id) {
    if (id.startsWith('web:')) return _pages.containsKey(id);
    if (id.startsWith('shell:')) return conn.shells.any((s) => s.terminalId == id);
    return conn.sessions.containsKey(id);
  }

  /// Opens tab [id] in the pane beside the focused one, splitting it off
  /// to the right when there is none: a page opened from a conversation
  /// stays next to it, as a side panel.
  void _openBeside(String id) {
    if (_layout.groupOf(id) case final g?) {
      setState(() {
        g.selected = id;
        _layout.focused = g;
      });
      return;
    }
    setState(() {
      final from = _layout.focused;
      final groups = _layout.groups.toList();
      final PaneGroup target;
      if (groups.length > 1) {
        final i = groups.indexOf(from);
        target = i + 1 < groups.length ? groups[i + 1] : groups[i - 1];
      } else {
        target = _layout.split(from, SplitSide.right) ?? from;
      }
      target.tabs.add(id);
      target.selected = id;
      _layout.focused = target;
    });
  }

  int _nextPage = 0;

  void _openPage(BrowserPage page) {
    var id = 'web:${_nextPage++}';
    while (_pages.containsKey(id)) {
      id = 'web:${_nextPage++}';
    }
    _pages[id] = page;
    _openBeside(id);
  }

  void _openShellTab(ShellInfo shell, {String? title}) {
    if (!_isWide) {
      unawaited(showShellTerminal(context, conn, shell, title: title));
      return;
    }
    setState(() => _layout.open(shell.terminalId));
  }

  /// What tab [id] shows on its tab: an icon and a title.
  (Widget, String, bool)? _tabLook(String id) {
    final p = Palette.of(context);
    if (id.startsWith('web:')) {
      final page = _pages[id];
      if (page == null) return null;
      return (Icon(page.port == null ? Icons.public : Icons.lan_outlined, size: 12, color: p.muted), page.label, false);
    }
    if (id.startsWith('shell:')) {
      final sh = conn.shells.where((s) => s.terminalId == id).firstOrNull;
      if (sh == null) return null;
      final proj = conn.projectById(sh.projectId)?.name ?? sh.cwd.split('/').last;
      return (Icon(Icons.terminal, size: 12, color: p.muted), '$proj · ${sh.shell}', false);
    }
    final s = conn.sessions[id];
    if (s == null) return null;
    return (
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          StatusIcon(s.state, size: 11, agents: s.agentsOnly),
          const SizedBox(width: 4),
          AgentIcon(s.agent ?? 'claude', size: 11, badge: conn.badgeOf(s), badgeLabel: conn.badgeLabelOf(s)),
        ],
      ),
      s.title,
      s.bypass,
    );
  }

  /// What a pane shows for tab [id].
  Widget _tabBody(String id, bool focused) {
    final p = Palette.of(context);
    if (id.startsWith('web:')) {
      final page = _pages[id]!;
      return BrowserView(key: ValueKey(id), page: page, onClose: () => _close(id));
    }
    if (id.startsWith('shell:')) {
      final sh = conn.shells.firstWhere((s) => s.terminalId == id);
      return ColoredBox(
        color: p.bg,
        child: TerminalPanel(key: ValueKey(id), ctl: conn.shellTerminal(sh), focusRequest: focused ? _focusRequest : 0),
      );
    }
    return ColoredBox(
      color: p.bg,
      child: SessionView(
        key: ValueKey(id),
        conn: conn,
        sessionId: id,
        embedded: true,
        inspectorShown: _showInspector && focused,
        shellOpen: _terminals.contains(id),
        onOpenShell: () => _openShell(id),
        onCloseShell: () => setState(() => _terminals.remove(id)),
        onOpenSession: _open,
        focusRequest: focused ? _focusRequest : 0,
      ),
    );
  }

  /// Bumped when the keyboard moves between tabs, for the focused pane
  /// to take the focus.
  int _focusRequest = 0;

  // Dragging the sidebar's edge: it follows the pointer, folds away when
  // dragged far enough left, and comes back if dragged right again before
  // letting go.
  final _bodyKey = GlobalKey();
  bool _sidebarDrag = false, _sidebarFolded = false;

  /// Left of this (from the window's left edge), the sidebar folds.
  static const _foldAt = 120.0;

  void _dragSidebar(AppState app, Offset global) {
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final x = box.globalToLocal(global).dx;
    final folded = x < _foldAt;
    if (!_sidebarDrag || folded != _sidebarFolded) {
      setState(() {
        _sidebarDrag = true;
        _sidebarFolded = folded;
      });
    }
    if (!folded) {
      // With the inspector open, the sidebar stops where the inspector
      // would be squeezed out.
      final most = box.size.width - 5 - 5 - _minCenter - _minInspector;
      app.setPaneWidths(sidebar: _inspector && _selected != null && x > most ? most : x);
    }
  }

  /// How far in from the window's edge a swipe brings a hidden panel in.
  static const _swipeEdge = 20.0;

  /// Which swipe a touch at [at] in the body (of [size]) could be: from
  /// the edge by a hidden panel, or across a shown one.
  PanelSwipeKind? _swipeZone(AppState app, Offset at, Size size) {
    if (_sidebarDrag) return null;
    if (_sidebar) {
      if (at.dx < app.sidebarWidth) return PanelSwipeKind.closeLeft;
    } else if (at.dx < _swipeEdge) {
      return PanelSwipeKind.openLeft;
    }
    if (_showInspector) {
      if (at.dx > size.width - _inspectorShown) return PanelSwipeKind.closeRight;
    } else if (_roomForInspector && _selected != null && at.dx > size.width - _swipeEdge) {
      return PanelSwipeKind.openRight;
    }
    return null;
  }

  void _swiped(PanelSwipeKind kind) => setState(() {
    switch (kind) {
      case PanelSwipeKind.openLeft || PanelSwipeKind.closeLeft:
        _sidebar = kind == PanelSwipeKind.openLeft;
      case PanelSwipeKind.openRight || PanelSwipeKind.closeRight:
        _inspector = kind == PanelSwipeKind.openRight;
    }
  });

  void _endSidebarDrag(AppState app) {
    setState(() {
      if (_sidebarFolded) _sidebar = false;
      _sidebarDrag = _sidebarFolded = false;
    });
    app.setPaneWidths(save: true);
  }

  void _cycleTab(int step) => setState(() {
    _layout.cycle(step);
    _focusRequest++;
  });

  void _closeOthers(String id) => setState(() {
    final others = [...?_layout.groupOf(id)?.tabs]..remove(id);
    others.forEach(_discardIfFresh);
    _terminals.removeAll(others);
    _layout.closeOthers(id);
  });

  /// Splits the focused group: its tab moves to the new pane, or, when it
  /// is the only one, the new pane starts empty for the next session.
  void _split(SplitSide side, {PaneGroup? group, String? tab}) {
    final g = group ?? _layout.focused;
    // Too small to halve: the panes would be too narrow (or short) to use.
    final extra = _splitExtra(side);
    if (!_layout.canSplit(g, side, extra: extra)) {
      showToast(context, '공간이 부족해 분할할 수 없습니다');
      return;
    }
    setState(() {
      final move = tab ?? (g.tabs.length > 1 ? g.selected : null);
      _layout.split(g, side, move: move, extra: extra);
    });
  }

  /// Room a split on [side] gains besides the pane's own: side by side,
  /// the inspector's, which gives way to the panes.
  double _splitExtra(SplitSide side) {
    final horizontal = side == SplitSide.left || side == SplitSide.right;
    return horizontal && _showInspector ? AppScope.read(context).inspectorWidth + 5 : 0.0;
  }

  void _closeGroup(PaneGroup g) => setState(() {
    g.tabs.forEach(_discardIfFresh);
    _terminals.removeAll(g.tabs);
    _layout.removeGroup(g);
  });

  /// Opens session [id]'s shell under it (it stays open: the panel's own
  /// bar closes it).
  void _openShell(String id) => setState(() => _terminals.add(id));

  Future<void> _newSession(Project? project, {bool scratch = false}) async {
    if (!conn.connected) return;
    if (!scratch) project ??= conn.projectById(conn.sessions[_selected]?.projectId);
    // Opens straight into the conversation; Claude Code starts with the
    // first message, using the saved permission and project worktree settings.
    await guard(context, () async {
      // The agent picked last, if the server has it.
      final app = AppScope.of(context);
      final last = conn.preferredAgent(app.lastAgent);
      bool usable(String id) => conn.installedAgents.any((a) => a.id == id);
      // Else the first agent offered (null: the server's own, Claude Code).
      final agent = usable(last) ? last : conn.installedAgents.firstOrNull?.id;
      Future<SessionInfo> create() => conn.createSession(
        projectId: project?.id,
        lazy: true,
        agent: agent,
        permissionMode: app.bypassPermissionsByDefault ? PermissionMode.bypass : null,
      );
      SessionInfo s;
      try {
        s = await create();
      } on RpcException catch (e) {
        // Docker mode, and the project has no Sailfile yet: pick or write
        // one, then the session.
        if (e.code != RpcException.sailfileMissing || project == null || !mounted) rethrow;
        if (!await showSailfileDialog(context, conn, project)) return;
        s = await create();
      }
      if (mounted) _open(s.id);
    });
  }

  Future<void> _addProject() async {
    final added = await showAddProjectDialog(context, conn);
    if (added != null && added.startSession && mounted) await _newSession(added.project);
  }

  void _settings() =>
      showPanel(context, SettingsScreen(conn: conn, commands: commandsOf(_ownMenus())), width: 860, height: 680);

  void _about() => showAboutDialog(
    context: context,
    applicationName: 'Halyard',
    applicationIcon: Image.asset('assets/icon.png', width: 56, height: 56),
    applicationVersion: [
      if (AppVersion.text.isNotEmpty) AppVersion.text,
      if (conn.info != null) 'Sailboat ${conn.info!.version}',
    ].join('\n'),
    applicationLegalese: '내 서버의 코딩 에이전트를 원격으로 씁니다.',
  );

  Future<void> _rename(SessionController ctl) async {
    final t = await promptText(context, title: '세션 이름 바꾸기', initial: ctl.info?.title);
    if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
  }

  Future<void> _delete(SessionController ctl) async {
    final ok = await confirmAction(
      context,
      title: '이 세션을 삭제할까요?',
      body: ctl.info?.worktree != null ? 'worktree 폴더를 정리합니다. 브랜치는 남겨 둡니다.' : 'Halyard 목록에서 지웁니다.',
      confirm: '삭제',
      destructive: true,
    );
    if (ok && mounted) await guard(context, ctl.delete);
  }

  Future<void> _bypass(SessionController ctl) async {
    final ok = await confirmAction(
      context,
      title: '권한 건너뛰기를 켤까요?',
      body: '에이전트가 모든 도구를 묻지 않고 실행합니다. 격리된 환경에서만 쓰세요.',
      confirm: '켜기',
      destructive: true,
    );
    if (ok && mounted) await guard(context, () => ctl.setMode(PermissionMode.bypass));
  }

  void _palette() => showPalette(
    context,
    conn: conn,
    openSession: _open,
    newSession: _newSession,
    addProject: _addProject,
    openSettings: _settings,
  );

  /// What the window's chrome shows of the connection: the title bar, the
  /// menus (on macOS sent to the system on every build), a phone's app bar.
  /// The screen builds again when this changes, not on every push about
  /// some session; the sidebar and the panes follow the connection
  /// themselves.
  Object _chrome() {
    final info = _selected == null ? null : conn.sessions[_selected];
    return (
      conn.status,
      conn.error,
      conn.profile.label,
      conn.profile.url,
      conn.route,
      conn.routeUrl,
      conn.profile.direct.isEmpty,
      conn.profile.local,
      conn.waitingSessions.length,
      conn.agents.length,
      info?.state,
      info?.permissionMode,
      info?.running,
      info?.agent,
      _layout.tabs.join('\n'),
      _selected,
      _layout.isSplit,
    );
  }

  Object? _shownChrome;

  void _onConn() {
    if (!mounted) return;
    // Forget tabs of deleted sessions.
    _layout.retain(_tabAlive);
    _restore();
    if (_chrome() != _shownChrome) setState(() {});
  }

  /// The layout last built: wide, narrow, or none yet.
  bool? _wasWide;

  /// From the wide layout to a phone's (a tablet turned upright), or
  /// opened narrow on a layout a wide one left: the session it showed goes
  /// on full-screen, as a phone shows one. Back to the wide layout (the
  /// tablet turned again), the session on full-screen goes into the panes.
  void _followLayout(bool wide) {
    final was = _wasWide;
    _wasWide = wide;
    if (wide) {
      final route = _phoneRoute, id = _phoneOpen;
      if (was != false || route == null || id == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_isWide || _phoneRoute != route || !route.isActive) return;
        _phoneOpen = _phoneRoute = null;
        setState(() => _layout.open(id));
        Navigator.of(context).removeRoute(route);
      });
      return;
    }
    if (was == false) return;
    final sel = _selected;
    if (sel == null || _phoneOpen != null || !conn.sessions.containsKey(sel)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_isWide && _phoneOpen == null) _open(sel, instant: true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    _layout.retain(_tabAlive);
    _restore();
    _shownChrome = _chrome();
    final wide = _isWide;
    _followLayout(wide);
    final sidebar = Sidebar(
      conn: conn,
      selected: wide ? _selected : null,
      onOpen: _open,
      onNewSession: _newSession,
      onNewScratch: () => _newSession(null, scratch: true),
      onAddProject: _addProject,
    );
    if (!wide) {
      return Scaffold(
        // Nothing here takes text: the keyboard (a dialog's) goes over the
        // list rather than squeezing the banner and the sidebar's footers.
        resizeToAvoidBottomInset: false,
        appBar: belowTitleBar(_phoneBar(context)),
        body: Column(
          children: [
            if (conn.status != LinkStatus.connected) _StatusBanner(conn: conn),
            Expanded(child: sidebar),
          ],
        ),
      );
    }
    final menus = _menus();
    return WindowScope(
      openPage: _openPage,
      openShell: _openShellTab,
      child: MacMenuBar(
        menus: menus,
        onAbout: _cmd(_about),
        onSettings: _cmd(_settings),
        child: Scaffold(
          body: Column(
            children: [
              RepaintBoundary(
                child: TitleBar(
                  menus: menus,
                  leading: [
                    // The sidebar's toggle sits by the sidebar, the
                    // inspector's at the right end, as in Xcode or Finder.
                    IconBtn(
                      icon: _sidebar ? Icons.view_sidebar : Icons.view_sidebar_outlined,
                      mirrored: true,
                      tooltip: _sidebar ? '사이드바 숨기기 (${modKey}B)' : '사이드바 보기 (${modKey}B)',
                      onPressed: () => setState(() => _sidebar = !_sidebar),
                    ),
                  ],
                  center: _titleCenter(context),
                  trailing: _titleTrailing(context),
                ),
              ),
              Expanded(
                child: PanelSwipe(
                  zoneAt: (at, size) => _swipeZone(app, at, size),
                  onSwipe: _swiped,
                  child: Row(
                    key: _bodyKey,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_sidebar || _sidebarDrag) ...[
                        // Folded while dragged past its fold point: kept in
                        // the tree (an empty box) so the drag goes on.
                        if (_sidebarFolded)
                          const SizedBox.shrink()
                        else
                          // Each pane its own layer: a scroll or a spinner in
                          // one does not redraw the others, and Skia can keep
                          // a still pane's picture between frames.
                          SizedBox(
                            width: app.sidebarWidth,
                            child: RepaintBoundary(child: sidebar),
                          ),
                        PaneResizer(
                          onDrag: (_) {},
                          onDragTo: (global) => _dragSidebar(app, global),
                          onEnd: () => _endSidebarDrag(app),
                          onReset: () => app.setPaneWidths(sidebar: AppState.defaultSidebarWidth, save: true),
                        ),
                      ],
                      // The panes show their sessions' titles and states:
                      // they follow every push, the chrome above does not.
                      Expanded(
                        child: ListenableBuilder(listenable: conn, builder: (context, _) => _center(context)),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The server menu, from the title bar's server button (a phone's title).
  List<PopupMenuEntry<String>> _serverMenu(BuildContext context) {
    final p = Palette.of(context);
    final app = AppScope.of(context);
    // Where each server is, in grey after its name: the button and the
    // menu show the same.
    String where(ServerProfile s) => s.local ? '로컬' : Uri.tryParse(s.url)?.host ?? '';
    // The name comes first; a long address gives way.
    Widget item(String name, String where) => Row(
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            where,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: p.muted),
          ),
        ),
      ],
    );
    // A server row: checked like menuItem's, with the address in grey.
    PopupMenuItem<String> server(String value, bool current, Widget child) => PopupMenuItem<String>(
      value: value,
      height: menuItemHeight,
      child: Row(
        children: [
          current ? Icon(Icons.check, size: 15, color: p.accent) : const SizedBox(width: 15),
          const SizedBox(width: 8),
          Flexible(child: child),
        ],
      ),
    );
    // The actions first: with dozens of servers they would be at the end
    // of a long scroll.
    return [
      menuItem('+', '서버 추가…', checked: false),
      _named('share', '다른 기기에서 ', conn.profile.label, ' 연결…', enabled: conn.connected),
      _named('alias', '', conn.profile.label, ' 별칭 정하기…'),
      const PopupMenuDivider(),
      if (LocalServer.supported) ...[
        server('local', conn.profile.local, item(app.localServer?.label ?? LocalServer.thisComputer, '로컬')),
        if (app.remoteServers.isNotEmpty) const PopupMenuDivider(),
      ],
      for (final s in app.remoteServers)
        server(s.serverId, s.serverId == conn.profile.serverId, item(s.label, where(s))),
    ];
  }

  /// A menu item about server [name] (as [menuItem] lays it out, unchecked):
  /// a long name gives way, never what the item does.
  PopupMenuItem<String> _named(String value, String before, String name, String after, {bool enabled = true}) =>
      PopupMenuItem<String>(
        value: value,
        enabled: enabled,
        height: menuItemHeight,
        child: Row(
          children: [
            const SizedBox(width: 15 + 8),
            Flexible(
              child: Builder(
                builder: (context) {
                  // Measured against the widest a menu gets (280, less
                  // its padding and the check's room): a menu sizes to its
                  // items' intrinsic widths, which a LayoutBuilder lacks.
                  final whole = TextPainter(
                    text: TextSpan(text: '$before$name$after', style: DefaultTextStyle.of(context).style),
                    textDirection: Directionality.of(context),
                    textScaler: MediaQuery.textScalerOf(context),
                    maxLines: 1,
                  )..layout();
                  final fits = whole.width <= 280 - 2 * 16 - 23;
                  whole.dispose();
                  if (fits) return Text('$before$name$after', maxLines: 1);
                  return Row(
                    children: [
                      if (before.isNotEmpty) Text(before, maxLines: 1),
                      Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                      Text(after, maxLines: 1),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      );

  void _serverPicked(BuildContext context, String v) {
    final app = AppScope.of(context);
    if (v == '+') {
      showPanel(context, const PairScreen(), width: 620, height: 600);
    } else if (v == 'share') {
      showShareServer(context, conn);
    } else if (v == 'alias') {
      editAlias(context, conn.profile);
    } else if (v == 'local') {
      guard(context, app.useLocal);
    } else {
      app.select(app.servers.firstWhere((s) => s.serverId == v));
    }
  }

  Widget _titleCenter(BuildContext context) {
    final p = Palette.of(context);
    final where = conn.profile.local ? '로컬' : Uri.tryParse(conn.profile.url)?.host ?? '';
    return Row(
      children: [
        Flexible(
          flex: 2,
          // Its own Material, shaped like the box, so the button's ink shows.
          child: Material(
            type: MaterialType.transparency,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            clipBehavior: Clip.antiAlias,
            child: PopupMenuButton<String>(
              popUpAnimationStyle: AnimationStyle.noAnimation,
              tooltip: '서버',
              onSelected: (v) => _serverPicked(context, v),
              itemBuilder: (_) => _serverMenu(context),
              // Narrow (a small window, zoomed in): the address gives way,
              // then the name; the dot and the chevron stay.
              child: LayoutBuilder(
                builder: (context, box) {
                  final roomy = box.maxWidth >= 140, named = box.maxWidth >= 72;
                  // Not even the dot and the chevron fit: the bar is too
                  // crowded for the button (the settings still list servers).
                  if (box.maxWidth < 36) return const SizedBox.shrink();
                  return Container(
                    height: 28,
                    padding: EdgeInsets.symmetric(horizontal: named ? 8 : 4),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _LinkDot(conn.status, route: conn.profile.direct.isEmpty ? null : conn.route, url: conn.routeUrl),
                        if (named) ...[
                          const SizedBox(width: 7),
                          // The name matters more than the tunnel address,
                          // which gives way first.
                          Flexible(
                            flex: 2,
                            child: Text(conn.profile.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ],
                        if (roomy) ...[
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              '· $where',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: p.muted),
                            ),
                          ),
                        ],
                        const SizedBox(width: 2),
                        Icon(Icons.expand_more, size: 14, color: p.muted),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        // The search box shrinks with the window instead of pushing the
        // buttons off it.
        Flexible(
          flex: 3,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            // The fill on the Material, so the hover shows over it.
            child: Material(
              color: p.bg,
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                onTap: _palette,
                borderRadius: BorderRadius.circular(8),
                // Narrow: the shortcut gives way, then the words; the icon
                // still opens the palette.
                child: LayoutBuilder(
                  builder: (context, box) {
                    final words = box.maxWidth >= 90, kbd = box.maxWidth >= 170;
                    // No room even for the icon: ⌘K still opens the palette.
                    if (box.maxWidth < 26) return const SizedBox.shrink();
                    return Container(
                      height: 28,
                      padding: EdgeInsets.symmetric(horizontal: words ? 8 : 4),
                      decoration: BoxDecoration(
                        border: Border.all(color: p.border),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.search, size: 14, color: p.muted),
                          if (words) ...[
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '세션, 프로젝트, 명령 검색',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.muted, fontSize: 12.5),
                              ),
                            ),
                          ],
                          if (kbd) Kbd('${modKey}K'),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
        const Spacer(),
      ],
    );
  }

  List<Widget> _titleTrailing(BuildContext context) {
    final p = Palette.of(context);
    final waiting = conn.waitingSessions.length;
    return [
      if (waiting > 0)
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Pill(
            '$waiting',
            color: p.amber,
            icon: const StatusIcon(SessionState.waiting, size: 11),
            tooltip: '응답을 기다리는 세션 $waiting개',
          ),
        ),
      NotificationCenterButton(notices: AppScope.of(context).notices),
      IconBtn(
        icon: _inspector ? Icons.view_sidebar : Icons.view_sidebar_outlined,
        tooltip: _inspector ? '정보 패널 숨기기 (${modKey}I)' : '정보 패널 보기 (${modKey}I)',
        onPressed: () => setState(() => _inspector = !_inspector),
      ),
      IconBtn(icon: Icons.settings_outlined, tooltip: '설정 ($modKey,)', onPressed: _settings),
    ];
  }

  PreferredSizeWidget _phoneBar(BuildContext context) {
    return AppBar(
      // The server's name opens the server menu, as on the desktop.
      title: PopupMenuButton<String>(
        tooltip: '서버 바꾸기',
        position: PopupMenuPosition.under,
        onSelected: (v) => _serverPicked(context, v),
        itemBuilder: (_) => _serverMenu(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _LinkDot(conn.status, route: conn.profile.direct.isEmpty ? null : conn.route, url: conn.routeUrl),
              const SizedBox(width: 8),
              Flexible(child: Text(conn.profile.label, overflow: TextOverflow.ellipsis)),
              const SizedBox(width: 2),
              Icon(Icons.expand_more, size: 18, color: Palette.of(context).muted),
            ],
          ),
        ),
      ),
      actions: [
        IconBtn(icon: Icons.search, tooltip: '검색', onPressed: _palette),
        NotificationCenterButton(notices: AppScope.of(context).notices),
        IconBtn(icon: Icons.settings_outlined, tooltip: '설정', onPressed: _settings),
        const SizedBox(width: 6),
      ],
    );
  }

  Widget _center(BuildContext context) {
    final sel = _selected;
    if (conn.status != LinkStatus.connected && _tabs.isEmpty) {
      return Center(
        child: SizedBox(width: 460, child: _StatusBanner(conn: conn)),
      );
    }
    if (sel == null && !_layout.isSplit) {
      return EmptyState(
        icon: Icons.forum_outlined,
        title: '세션을 고르거나 새로 시작하세요',
        body: '왼쪽에서 세션을 열거나, ${modKey}K로 무엇이든 찾을 수 있습니다.',
        action: Wrap(
          spacing: 8,
          children: [
            if (conn.canCreate)
              FilledButton.icon(
                onPressed: () => _newSession(null),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('새 세션'),
              ),
            if (!conn.isGuest)
              OutlinedButton.icon(
                onPressed: _addProject,
                icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                label: const Text('프로젝트 추가'),
              ),
          ],
        ),
      );
    }
    final app = AppScope.of(context);
    return LayoutBuilder(builder: (context, box) => _centerRow(context, app, sel, box.maxWidth));
  }

  /// The panes and, beside them, the inspector as wide as it was made, or
  /// as wide as leaves the panes [_minCenter].
  Widget _centerRow(BuildContext context, AppState app, String? sel, double width) {
    // Panes side by side each keep their least width: the inspector gives
    // way to them as to one pane's.
    final columns = _layout.columns;
    final room = width - 5 - math.max(_minCenter, columns * PaneLayout.minPane + 5 * (columns - 1)); // 5: the resizer
    _roomForInspector = room >= _minInspector;
    _showInspector = _inspector && _roomForInspector && sel != null;
    final inspectorWidth = app.inspectorWidth.clamp(_minInspector, room < _minInspector ? _minInspector : room);
    _inspectorShown = inspectorWidth;
    final running = conn.sessions[sel]?.running ?? false;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SplitPanes(layout: _layout, group: _pane, onChanged: () => setState(() {})),
        ),
        // The inspector follows the focused pane.
        if (_showInspector) ...[
          PaneResizer(
            // From the width it shows at, which may be less than it was made.
            onDrag: (dx) => app.setPaneWidths(inspector: (inspectorWidth - dx).clamp(_minInspector, room)),
            onEnd: () => app.setPaneWidths(save: true),
            onReset: () => app.setPaneWidths(inspector: AppState.defaultInspectorWidth, save: true),
          ),
          SizedBox(
            width: inspectorWidth,
            child: RepaintBoundary(
              child: Inspector(
                key: ValueKey('inspector-$sel'),
                ctl: conn.controller(sel!),
                projectPath: conn.projectById(conn.sessions[sel]?.projectId)?.path,
                onTerminal: running && conn.fullAccess(conn.sessions[sel]) ? () => app.setTerminalView(sel, true) : null,
              ),
            ),
          ),
        ],
      ],
    );
  }

  bool _roomForInspector = false, _showInspector = false;

  /// The inspector's width as last laid out.
  double _inspectorShown = 0;

  /// One pane: its tabs and the session it shows.
  Widget _pane(BuildContext context, PaneGroup g) {
    final focused = g == _layout.focused;
    final sel = g.selected;
    return Listener(
      // Clicking anywhere in a pane focuses it.
      onPointerDown: (_) {
        if (_layout.focused != g) setState(() => _layout.focused = g);
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Tabs(
            look: _tabLook,
            group: g,
            focused: focused,
            split: _layout.isSplit,
            onSelect: (id) => setState(() {
              g.selected = id;
              _layout.focused = g;
            }),
            onClose: _close,
            onCloseOthers: _closeOthers,
            onSplit: (id, side) => _split(side, group: g, tab: g.tabs.length > 1 ? id : null),
            onCloseGroup: () => _closeGroup(g),
            onDrop: (id, index) => setState(() => _layout.move(id, g, index: index)),
          ),
          Expanded(
            child: _PaneBody(
              dim: _layout.isSplit && !focused,
              onDrop: (id, side) => setState(() {
                // No room to split there: the tab moves into the pane.
                if (side == null || _layout.split(g, side, move: id, extra: _splitExtra(side)) == null) {
                  _layout.move(id, g);
                }
              }),
              child: sel == null
                  ? EmptyState(
                      icon: Icons.space_dashboard_outlined,
                      title: '빈 영역',
                      body: '왼쪽에서 세션을 열면 이 영역에 열립니다. 다른 영역의 탭을 끌어다 놓아도 됩니다.',
                      action: OutlinedButton(onPressed: () => _closeGroup(g), child: const Text('영역 닫기')),
                    )
                  : _tabBody(sel, focused),
            ),
          ),
        ],
      ),
    );
  }
}

/// A pane's content: takes tabs dropped on it (a side splits the pane
/// there, the middle moves the tab in), and dims while another pane has
/// the focus.
class _PaneBody extends StatefulWidget {
  const _PaneBody({required this.child, required this.dim, required this.onDrop});
  final Widget child;
  final bool dim;
  final void Function(String id, SplitSide? side) onDrop;

  @override
  State<_PaneBody> createState() => _PaneBodyState();
}

class _PaneBodyState extends State<_PaneBody> {
  SplitSide? _side;

  SplitSide? _sideAt(Offset global) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return dropSide(box.size, box.globalToLocal(global));
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return DragTarget<String>(
      onMove: (d) {
        final s = _sideAt(d.offset);
        if (s != _side) setState(() => _side = s);
      },
      onAcceptWithDetails: (d) => widget.onDrop(d.data, _sideAt(d.offset)),
      builder: (context, candidates, _) => Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (widget.dim && AppScope.of(context).unfocusedDim > 0)
            IgnorePointer(
              child: ColoredBox(color: p.bg.withValues(alpha: AppScope.of(context).unfocusedDim)),
            ),
          if (candidates.isNotEmpty) DropHint(_side),
        ],
      ),
    );
  }
}

class _Tabs extends StatefulWidget {
  const _Tabs({
    required this.look,
    required this.group,
    required this.focused,
    required this.split,
    required this.onSelect,
    required this.onClose,
    required this.onCloseOthers,
    required this.onSplit,
    required this.onCloseGroup,
    required this.onDrop,
  });

  /// A tab's icon, title and whether it bypasses permissions; null for
  /// one with nothing to show any more.
  final (Widget, String, bool)? Function(String id) look;
  final PaneGroup group;

  /// This pane has the focus.
  final bool focused;

  /// There is more than one pane.
  final bool split;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onClose;
  final ValueChanged<String> onCloseOthers;
  final void Function(String id, SplitSide side) onSplit;
  final VoidCallback onCloseGroup;

  /// A tab dragged onto this tab bar: before the tab at index, or at the
  /// end when it lands past the last one.
  final void Function(String id, int index) onDrop;

  @override
  State<_Tabs> createState() => _TabsState();
}

class _TabsState extends State<_Tabs> {
  final _scroll = ScrollController();

  /// Each tab's key, to bring the selected one into sight.
  final _keys = <String, GlobalKey>{};

  /// The selected tab last brought into sight.
  String? _shown;

  PaneGroup get group => widget.group;
  bool get focused => widget.focused;
  bool get split => widget.split;
  ValueChanged<String> get onSelect => widget.onSelect;
  ValueChanged<String> get onClose => widget.onClose;
  ValueChanged<String> get onCloseOthers => widget.onCloseOthers;
  void Function(String id, SplitSide side) get onSplit => widget.onSplit;
  VoidCallback get onCloseGroup => widget.onCloseGroup;
  void Function(String id, int index) get onDrop => widget.onDrop;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Brings the selected tab into sight once it is laid out, whenever it
  /// changes: from the keyboard, the sidebar, the palette, a notification.
  void _reveal() {
    final id = group.selected;
    if (id == _shown) return;
    _shown = id;
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _bringIntoSight(id, 0));
  }

  void _bringIntoSight(String id, int attempt) {
    if (!mounted || group.selected != id) return;
    final ctx = _keys[id]?.currentContext;
    final box = ctx != null && ctx.mounted ? ctx.findRenderObject() : null;
    if (box != null && box.attached && _scroll.hasClients) {
      // Only a tab cut off by an edge moves, to that edge: a click on one
      // in sight leaves the bar where it is.
      final pos = _scroll.position, viewport = RenderAbstractViewport.of(box);
      final atStart = viewport.getOffsetToReveal(box, 0).offset, atEnd = viewport.getOffsetToReveal(box, 1).offset;
      final to = pos.pixels > atStart
          ? atStart
          : pos.pixels < atEnd
          ? atEnd
          : null;
      if (to != null) {
        pos.animateTo(
          to.clamp(pos.minScrollExtent, pos.maxScrollExtent),
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
        );
      }
      return;
    }
    // Far along the bar, not built yet: jump to about where it is, and
    // look again once that is laid out.
    final i = group.tabs.indexOf(id);
    if (i < 0 || attempt >= 4 || !_scroll.hasClients) return;
    final pos = _scroll.position;
    pos.jumpTo(pos.maxScrollExtent * i / math.max(1, group.tabs.length - 1));
    WidgetsBinding.instance.addPostFrameCallback((_) => _bringIntoSight(id, attempt + 1));
  }

  /// A plain (vertical) mouse wheel over the bar scrolls it sideways.
  void _wheel(PointerSignalEvent e) {
    if (e is! PointerScrollEvent || e.scrollDelta.dx != 0 || !_scroll.hasClients) return;
    GestureBinding.instance.pointerSignalResolver.register(e, (_) {
      final pos = _scroll.position;
      pos.jumpTo((pos.pixels + e.scrollDelta.dy).clamp(pos.minScrollExtent, pos.maxScrollExtent));
    });
  }

  Future<void> _menu(BuildContext context, String id, Offset at) async {
    final v = await showMenu<String>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      context: context,
      position: menuAt(context, at),
      items: [
        menuItem('close', '닫기'),
        menuItem('others', '다른 탭 닫기'),
        const PopupMenuDivider(),
        menuItem('right', '오른쪽으로 분할'),
        menuItem('down', '아래로 분할'),
        menuItem('left', '왼쪽으로 분할'),
        menuItem('up', '위로 분할'),
      ],
    );
    switch (v) {
      case 'close':
        onClose(id);
      case 'others':
        onCloseOthers(id);
      case 'right' || 'down' || 'left' || 'up':
        onSplit(id, SplitSide.values.byName(v!));
    }
  }

  Widget _tab(BuildContext context, String id, (Widget, String, bool) s) {
    final (icon, title, bypass) = s;
    final p = Palette.of(context);
    final selected = id == group.selected;
    // The selected tab is open at the bottom, over the bar's bottom line,
    // so it runs into the session below it.
    final tab = Material(
      color: selected ? p.bg : Colors.transparent,
      shape: selected
          ? const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(8)))
          : const RoundedRectangleBorder(),
      child: GestureDetector(
        // Middle-click closes, right-click offers more, as tabs do in
        // desktop apps.
        onTertiaryTapUp: (_) => onClose(id),
        onSecondaryTapUp: (d) => _menu(context, id, d.globalPosition),
        child: InkWell(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
          // The selected tab is marked by its fill and outline already.
          hoverColor: selected ? Colors.transparent : p.hover,
          onTap: () => onSelect(id),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 240),
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(width: 8),
                if (bypass) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected && (focused || !split) ? p.text : p.muted,
                      fontWeight: selected ? FontWeight.w500 : null,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconBtn(icon: Icons.close, tooltip: '탭 닫기 ($modKey${'W'})', size: 13, onPressed: () => onClose(id)),
              ],
            ),
          ),
        ),
      ),
    );
    if (!selected) return tab;
    return CustomPaint(
      foregroundPainter: _OpenTabBorder(focused || !split ? p.border : p.border.withValues(alpha: 0.5)),
      child: tab,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final look = widget.look;
    _keys.removeWhere((id, _) => !group.tabs.contains(id));
    _reveal();
    return DragTarget<String>(
      // Past the last tab: to the end. The tabs themselves take drops
      // aimed at them, before this does.
      onWillAcceptWithDetails: (d) => group.tabs.length > 1 || !group.tabs.contains(d.data),
      onAcceptWithDetails: (d) => onDrop(d.data, group.tabs.length),
      builder: (context, candidates, _) => Container(
        height: 41,
        decoration: BoxDecoration(
          color: candidates.isNotEmpty ? p.accentSoft : p.panel,
          border: Border(
            // The focused pane's tab bar is marked when there are several.
            top: BorderSide(color: split && focused ? p.accent : Colors.transparent, width: 2),
          ),
        ),
        // The bottom line goes under the tabs, for the selected one to
        // cover.
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned(left: 0, right: 0, bottom: 0, child: Container(height: 1, color: p.border)),
            Row(
              children: [
                Expanded(
                  child: Listener(
                    onPointerSignal: _wheel,
                    child: ListView(
                      controller: _scroll,
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.only(left: 8, top: 4),
                      children: [
                        for (final id in group.tabs)
                          if (look(id) case final s?)
                            Padding(
                              padding: const EdgeInsets.only(right: 2),
                              child: Draggable<String>(
                                data: id,
                                dragAnchorStrategy: pointerDragAnchorStrategy,
                                feedback: Material(
                                  color: p.panel2,
                                  elevation: 4,
                                  borderRadius: BorderRadius.circular(8),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 240),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          s.$1,
                                          const SizedBox(width: 8),
                                          if (s.$3) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
                                          Flexible(
                                            child: Text(
                                              s.$2,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(color: p.text, fontSize: 13),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                childWhenDragging: Opacity(opacity: 0.4, child: _tab(context, id, s)),
                                child: _TabSlot(
                                  key: _keys.putIfAbsent(id, GlobalKey.new),
                                  id: id,
                                  onDrop: (dragged, after) => onDrop(dragged, group.tabs.indexOf(id) + (after ? 1 : 0)),
                                  child: _tab(context, id, s),
                                ),
                              ),
                            ),
                      ],
                    ),
                  ),
                ),
                IconBtn(
                  icon: Icons.vertical_split_outlined,
                  tooltip: '오른쪽으로 분할 ($modKey\\)',
                  size: 15,
                  onPressed: () => onSplit(group.selected ?? '', SplitSide.right),
                ),
                if (split) IconBtn(icon: Icons.close, tooltip: '영역 닫기', size: 15, onPressed: onCloseGroup),
                const SizedBox(width: 6),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// One tab as a drop target: a tab dropped on its left half goes before
/// it, on its right half after it, with a line marking where.
/// The selected tab's outline: left, top and right, rounded at the top,
/// and open at the bottom.
class _OpenTabBorder extends CustomPainter {
  _OpenTabBorder(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const r = 8.0;
    final w = size.width - 0.5, h = size.height;
    final path = Path()
      ..moveTo(0.5, h)
      ..lineTo(0.5, r)
      ..arcToPoint(const Offset(r, 0.5), radius: const Radius.circular(r - 0.5))
      ..lineTo(w - r + 0.5, 0.5)
      ..arcToPoint(Offset(w, r), radius: const Radius.circular(r - 0.5))
      ..lineTo(w, h);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(_OpenTabBorder old) => old.color != color;
}

class _TabSlot extends StatefulWidget {
  const _TabSlot({super.key, required this.id, required this.onDrop, required this.child});
  final String id;
  final void Function(String dragged, bool after) onDrop;
  final Widget child;

  @override
  State<_TabSlot> createState() => _TabSlotState();
}

class _TabSlotState extends State<_TabSlot> {
  bool? _after; // where a tab over this one would go; null when none is

  bool _afterAt(Offset global) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return true;
    return box.globalToLocal(global).dx > box.size.width / 2;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) => d.data != widget.id,
      onMove: (d) {
        final a = _afterAt(d.offset);
        if (a != _after) setState(() => _after = a);
      },
      onLeave: (_) => setState(() => _after = null),
      onAcceptWithDetails: (d) {
        final after = _afterAt(d.offset);
        setState(() => _after = null);
        widget.onDrop(d.data, after);
      },
      // Passthrough: the tab keeps the bar's full height.
      builder: (context, candidates, _) => Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (candidates.isNotEmpty && _after != null)
            Positioned(
              top: 4,
              bottom: 4,
              left: _after! ? null : 0,
              right: _after! ? 0 : null,
              child: Container(width: 2, color: p.accent),
            ),
        ],
      ),
    );
  }
}

class _LinkDot extends StatelessWidget {
  const _LinkDot(this.status, {this.route, this.url});
  final LinkStatus status;

  /// The address the connection was made to, to tell a direct one on the
  /// server's network from one through a router's port forward.
  final String? url;

  /// How the connection is made, said in the tip when the server has both.
  final LinkRoute? route;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final (color, tip) = switch (status) {
      LinkStatus.connected => (p.green, switch (route) {
        LinkRoute.lan => '연결됨 · ${routeLabel(LinkRoute.lan, url ?? '')}',
        LinkRoute.tunnel => '연결됨 · Cloudflare',
        null => '연결됨',
      }),
      LinkStatus.connecting => (p.amber, '연결 중…'),
      LinkStatus.offline => (p.red, '오프라인'),
      LinkStatus.rejected => (p.red, '페어링 필요'),
    };
    return Tooltip(
      message: tip,
      child: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final rejected = conn.status == LinkStatus.rejected;
    final connecting = conn.status == LinkStatus.connecting;
    // A phone's width: tighter, for the list below.
    final compact = isPhoneWidth(context);
    return Container(
      margin: EdgeInsets.all(compact ? 8 : 12),
      padding: EdgeInsets.all(compact ? 10 : 12),
      decoration: BoxDecoration(
        color: connecting ? p.panel2 : Color.alphaBlend(p.redSoft, p.panel),
        border: Border.all(color: connecting ? p.border : p.red.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          if (connecting) const Spinner(size: 14) else Icon(Icons.cloud_off_outlined, size: 16, color: p.red),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  connecting ? '연결 중…' : (rejected ? '서버가 이 기기를 거부했습니다' : '오프라인'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (conn.error != null && !connecting)
                  // Cut to two lines; the whole message is on hover.
                  Tooltip(
                    message: '${conn.profile.url}\n${conn.error}',
                    child: Text(
                      conn.error!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: p.muted),
                    ),
                  ),
              ],
            ),
          ),
          if (!rejected && !connecting) TextButton(onPressed: conn.wake, child: const Text('다시 시도')),
          TextButton(
            onPressed: () => showPanel(context, const PairScreen(), width: 620, height: 600),
            child: Text(rejected ? '다시 페어링' : '새 링크'),
          ),
        ],
      ),
    );
  }
}

/// A full-screen page that is there at once, without sliding in (going
/// back, it slides out as usual).
class _InstantRoute<T> extends MaterialPageRoute<T> {
  _InstantRoute({required super.builder});

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 300);
}

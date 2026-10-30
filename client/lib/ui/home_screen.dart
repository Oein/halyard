import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../app.dart';
import '../state/app_state.dart';
import '../core/models.dart';
import '../data/storage.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'add_project_dialog.dart';
import 'desktop_chrome.dart';
import 'inspector.dart';
import 'pair_screen.dart';
import 'palette.dart';
import 'session_view.dart';
import 'settings_screen.dart';
import 'sidebar.dart';
import 'theme.dart';
import 'widgets.dart';

const _wide = 840.0; // phones and tablets: sidebar beside the session from here
const _minCenter = 620.0; // the session's least width beside the inspector

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final List<String> _tabs = [];
  String? _selected;
  String? _phoneOpen; // the session pushed full-screen on a phone
  bool _inspector = true;
  bool _sidebar = true;
  final Set<String> _terminals = {};
  StreamSubscription<PermissionRequest>? _alerts;

  ServerConn get conn => widget.conn;

  @override
  void initState() {
    super.initState();
    _alerts = conn.alerts.listen(_onAlert);
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _alerts?.cancel();
    super.dispose();
  }

  /// Desktop builds always use the desktop layout.
  bool get _isWide => isDesktop || MediaQuery.sizeOf(context).width >= _wide;

  /// True unless a dialog or another page is on top.
  bool get _top => mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  // Windows and Linux: menu shortcuts work wherever the focus is. The
  // macOS menu bar handles its own.
  bool _onKey(KeyEvent e) {
    if (isMac || !_top) return false;
    return dispatchShortcut(_menus(), e);
  }

  VoidCallback _cmd(VoidCallback fn) => () {
    if (_top) fn();
  };

  SessionController? get _ctl => _selected == null ? null : conn.controller(_selected!);

  List<CommandMenu> _menus() {
    final ctl = _ctl;
    final info = _selected == null ? null : conn.sessions[_selected];
    final running = info?.running ?? false;
    final app = AppScope.read(context);
    return [
      CommandMenu('파일', [
        Command('새 세션', shortcut: mod(LogicalKeyboardKey.keyN), onSelected: _cmd(() => _newSession(null))),
        Command(
          '새 임시 세션',
          shortcut: mod(LogicalKeyboardKey.keyN, shift: true),
          onSelected: _cmd(() => _newSession(null, scratch: true)),
        ),
        Command('프로젝트 추가…', shortcut: mod(LogicalKeyboardKey.keyO), onSelected: _cmd(_addProject)),
        null,
        Command(
          '탭 닫기',
          shortcut: mod(LogicalKeyboardKey.keyW),
          onSelected: _selected == null ? null : _cmd(() => _close(_selected!)),
        ),
        if (!isMac) ...[
          null,
          Command('설정…', shortcut: mod(LogicalKeyboardKey.comma), onSelected: _cmd(_settings)),
          null,
          Command('종료', onSelected: () => windowManager.close()),
        ],
      ]),
      CommandMenu('보기', [
        Command('명령 팔레트…', shortcut: mod(LogicalKeyboardKey.keyK), onSelected: _cmd(_palette)),
        null,
        Command(
          _sidebar ? '사이드바 숨기기' : '사이드바 보기',
          shortcut: mod(LogicalKeyboardKey.keyB),
          onSelected: _cmd(() => setState(() => _sidebar = !_sidebar)),
        ),
        Command(
          _inspector ? '정보 패널 숨기기' : '정보 패널 보기',
          shortcut: mod(LogicalKeyboardKey.keyI),
          onSelected: _cmd(() => setState(() => _inspector = !_inspector)),
        ),
        Command(
          '터미널',
          shortcut: mod(LogicalKeyboardKey.backquote),
          onSelected: running ? _cmd(() => _toggleTerminal(_selected!)) : null,
        ),
        null,
        // Ctrl+Tab on every platform, as in browsers.
        Command(
          '다음 탭',
          shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true),
          onSelected: _tabs.length > 1 ? _cmd(() => _cycleTab(1)) : null,
        ),
        Command(
          '이전 탭',
          shortcut: const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true),
          onSelected: _tabs.length > 1 ? _cmd(() => _cycleTab(-1)) : null,
        ),
        null,
        Command('확대', shortcut: mod(LogicalKeyboardKey.equal), onSelected: () => app.stepZoom(1)),
        Command('축소', shortcut: mod(LogicalKeyboardKey.minus), onSelected: () => app.stepZoom(-1)),
        Command(
          '실제 크기',
          shortcut: mod(LogicalKeyboardKey.digit0),
          onSelected: app.zoom == 1 ? null : () => app.stepZoom(0),
        ),
        null,
        CommandMenu('테마', [
          Command('다크', onSelected: () => app.setThemeMode(ThemeMode.dark)),
          Command('라이트', onSelected: () => app.setThemeMode(ThemeMode.light)),
          Command('시스템 설정 따르기', onSelected: () => app.setThemeMode(ThemeMode.system)),
        ]),
      ]),
      CommandMenu('세션', [
        Command(
          '중단',
          onSelected: info?.state == SessionState.working ? _cmd(() => guard(context, ctl!.interrupt)) : null,
        ),
        CommandMenu('권한 모드', [
          for (final m in PermissionMode.regular)
            Command(
              (info?.permissionMode == m ? '✓ ' : '') + PermissionMode.label(m),
              onSelected: running ? _cmd(() => guard(context, () => ctl!.setMode(m))) : null,
            ),
          null,
          Command(
            '${info?.permissionMode == PermissionMode.bypass ? '✓ ' : ''}권한 건너뛰기 (bypass)…',
            danger: true,
            onSelected: running ? _cmd(() => _bypass(ctl!)) : null,
          ),
        ]),
        null,
        Command(
          '이름 바꾸기…',
          shortcut: const SingleActivator(LogicalKeyboardKey.f2),
          onSelected: ctl == null ? null : _cmd(() => _rename(ctl)),
        ),
        if (running)
          Command('Claude 멈추기', onSelected: _cmd(() => guard(context, ctl!.kill)))
        else
          Command('재개', onSelected: ctl == null ? null : _cmd(() => guard(context, ctl.resume))),
        null,
        Command('삭제…', danger: true, onSelected: ctl == null ? null : _cmd(() => _delete(ctl))),
      ]),
      CommandMenu('도움말', [Command('Halyard 정보', onSelected: _cmd(_about))]),
    ];
  }

  void _onAlert(PermissionRequest r) {
    if (!mounted || r.sessionId == _selected || r.sessionId == _phoneOpen) return;
    final s = conn.sessions[r.sessionId];
    showToast(context, '${s?.title ?? '세션'}에서 응답을 기다립니다', actionLabel: '열기', onAction: () => _open(r.sessionId));
  }

  void _open(String id) {
    if (_isWide) {
      setState(() {
        if (!_tabs.contains(id)) _tabs.add(id);
        _selected = id;
      });
    } else {
      _phoneOpen = id;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SessionScreen(conn: conn, sessionId: id),
        ),
      ).whenComplete(() {
        _phoneOpen = null;
        _discardIfFresh(id);
      });
    }
  }

  // A session nobody has talked to yet leaves no trace once its tab closes.
  void _discardIfFresh(String id) {
    if (conn.sessions[id]?.fresh ?? false) unawaited(conn.call('session.delete', {'id': id}).catchError((_) {}));
  }

  void _close(String id) {
    setState(() {
      final i = _tabs.indexOf(id);
      _tabs.remove(id);
      _terminals.remove(id);
      _discardIfFresh(id);
      if (_selected == id) _selected = _tabs.isEmpty ? null : _tabs[(i - 1).clamp(0, _tabs.length - 1)];
    });
  }

  void _cycleTab(int step) {
    if (_tabs.length < 2) return;
    final i = _tabs.indexOf(_selected ?? '');
    setState(() => _selected = _tabs[(i + step) % _tabs.length]);
  }

  void _closeOthers(String id) => setState(() {
    _tabs.where((t) => t != id).forEach(_discardIfFresh);
    _tabs.removeWhere((t) => t != id);
    _terminals.removeWhere((t) => t != id);
    _selected = id;
  });

  void _toggleTerminal(String id) =>
      setState(() => _terminals.contains(id) ? _terminals.remove(id) : _terminals.add(id));

  Future<void> _newSession(Project? project, {bool scratch = false}) async {
    if (!conn.connected) return;
    if (!scratch) project ??= conn.projectById(conn.sessions[_selected]?.projectId);
    // Opens straight into the conversation; Claude Code starts with the
    // first message, in the project's default mode and worktree setting.
    await guard(context, () async {
      final s = await conn.createSession(projectId: project?.id, lazy: true);
      if (mounted) _open(s.id);
    });
  }

  Future<void> _addProject() async {
    final added = await showAddProjectDialog(context, conn);
    if (added != null && added.startSession && mounted) await _newSession(added.project);
  }

  void _settings() => showPanel(context, SettingsScreen(conn: conn), width: 720, height: 680);

  void _about() => showAboutDialog(
    context: context,
    applicationName: 'Halyard',
    applicationIcon: Image.asset('assets/icon.png', width: 56, height: 56),
    applicationVersion: conn.info == null ? null : 'rcld ${conn.info!.version}',
    applicationLegalese: '내 서버의 Claude Code를 원격으로 씁니다.',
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
      body: 'Claude가 모든 도구를 묻지 않고 실행합니다. 격리된 환경에서만 쓰세요.',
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

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return ListenableBuilder(
      listenable: conn,
      builder: (context, _) {
        // Forget tabs of deleted sessions.
        _tabs.removeWhere((id) => !conn.sessions.containsKey(id));
        if (_selected != null && !_tabs.contains(_selected)) _selected = _tabs.lastOrNull;
        final sidebar = Sidebar(
          conn: conn,
          selected: _isWide ? _selected : null,
          onOpen: _open,
          onNewSession: _newSession,
          onNewScratch: () => _newSession(null, scratch: true),
          onAddProject: _addProject,
        );
        if (!_isWide) {
          return Scaffold(appBar: _phoneBar(context), body: sidebar);
        }
        final menus = _menus();
        return MacMenuBar(
          menus: menus,
          onAbout: _cmd(_about),
          onSettings: _cmd(_settings),
          child: Scaffold(
            body: Column(
              children: [
                TitleBar(menus: menus, center: _titleCenter(context), trailing: _titleTrailing(context)),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_sidebar) ...[
                        SizedBox(width: app.sidebarWidth, child: sidebar),
                        PaneResizer(
                          onDrag: (dx) => app.setPaneWidths(sidebar: app.sidebarWidth + dx),
                          onEnd: () => app.setPaneWidths(save: true),
                          onReset: () => app.setPaneWidths(sidebar: AppState.defaultSidebarWidth, save: true),
                        ),
                      ],
                      Expanded(child: _center(context)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _titleCenter(BuildContext context) {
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
    return Row(
      children: [
        Flexible(
          flex: 2,
          child: PopupMenuButton<String>(
            popUpAnimationStyle: AnimationStyle.noAnimation,
            tooltip: '서버',
            onSelected: (v) {
              if (v == '+') {
                showPanel(context, const PairScreen(), width: 620, height: 600);
              } else if (v == 'local') {
                guard(context, app.useLocal);
              } else {
                app.select(app.servers.firstWhere((s) => s.serverId == v));
              }
            },
            itemBuilder: (_) => [
              if (LocalServer.supported) ...[
                CheckedPopupMenuItem(
                  value: 'local',
                  checked: conn.profile.local,
                  child: item(app.localServer?.label ?? '이 Mac', '로컬'),
                ),
                if (app.remoteServers.isNotEmpty) const PopupMenuDivider(),
              ],
              for (final s in app.remoteServers)
                CheckedPopupMenuItem(
                  value: s.serverId,
                  checked: s.serverId == conn.profile.serverId,
                  child: item(s.name, where(s)),
                ),
              const PopupMenuDivider(),
              const PopupMenuItem(value: '+', child: Text('서버 추가…')),
            ],
            child: Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: p.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _LinkDot(conn.status),
                  const SizedBox(width: 7),
                  // The name matters more than the tunnel address, which
                  // gives way first.
                  Flexible(flex: 2, child: Text(conn.profile.label, maxLines: 1, overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      '· ${where(conn.profile)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.muted),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(Icons.expand_more, size: 14, color: p.muted),
                ],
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
            child: InkWell(
              onTap: _palette,
              borderRadius: BorderRadius.circular(6),
              child: Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: p.bg,
                  border: Border.all(color: p.border),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Icon(Icons.search, size: 14, color: p.muted),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '세션, 프로젝트, 명령 검색',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: p.muted, fontSize: 12.5),
                      ),
                    ),
                    Kbd('${modKey}K'),
                  ],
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
          child: Tooltip(
            message: '응답을 기다리는 세션 $waiting개',
            child: Pill('$waiting', color: p.amber, icon: const StatusIcon(SessionState.waiting, size: 11)),
          ),
        ),
      IconBtn(
        icon: _sidebar ? Icons.view_sidebar_outlined : Icons.view_sidebar,
        mirrored: true,
        tooltip: '사이드바 (${modKey}B)',
        onPressed: () => setState(() => _sidebar = !_sidebar),
      ),
      IconBtn(icon: Icons.settings_outlined, tooltip: '설정', onPressed: _settings),
    ];
  }

  PreferredSizeWidget _phoneBar(BuildContext context) {
    return AppBar(
      title: Row(
        children: [
          _LinkDot(conn.status),
          const SizedBox(width: 8),
          Flexible(child: Text(conn.profile.label, overflow: TextOverflow.ellipsis)),
        ],
      ),
      actions: [
        IconBtn(icon: Icons.search, tooltip: '검색', onPressed: _palette),
        IconBtn(icon: Icons.settings_outlined, tooltip: '설정', onPressed: _settings),
        const SizedBox(width: 6),
      ],
      bottom: conn.status == LinkStatus.connected
          ? null
          : PreferredSize(
              preferredSize: const Size.fromHeight(64),
              child: _StatusBanner(conn: conn),
            ),
    );
  }

  Widget _center(BuildContext context) {
    final sel = _selected;
    if (conn.status != LinkStatus.connected && _tabs.isEmpty) {
      return Center(
        child: SizedBox(width: 460, child: _StatusBanner(conn: conn)),
      );
    }
    if (sel == null) {
      return EmptyState(
        icon: Icons.forum_outlined,
        title: '세션을 고르거나 새로 시작하세요',
        body: '왼쪽에서 세션을 열거나, ${modKey}K로 무엇이든 찾을 수 있습니다.',
        action: Wrap(
          spacing: 8,
          children: [
            FilledButton.icon(
              onPressed: () => _newSession(null),
              icon: const Icon(Icons.add, size: 16),
              label: const Text('새 세션'),
            ),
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
    final roomForInspector =
        MediaQuery.sizeOf(context).width - (_sidebar ? app.sidebarWidth + 5 : 0) >= app.inspectorWidth + _minCenter;
    final showInspector = _inspector && roomForInspector;
    final running = conn.sessions[sel]?.running ?? false;
    return Column(
      children: [
        _Tabs(
          conn: conn,
          tabs: _tabs,
          selected: sel,
          onSelect: (id) => setState(() => _selected = id),
          onClose: _close,
          onCloseOthers: _closeOthers,
        ),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SessionView(
                  key: ValueKey(sel),
                  conn: conn,
                  sessionId: sel,
                  embedded: true,
                  inspectorShown: showInspector,
                  onToggleInspector: roomForInspector ? () => setState(() => _inspector = !_inspector) : null,
                  terminalOpen: _terminals.contains(sel),
                  onToggleTerminal: () => _toggleTerminal(sel),
                ),
              ),
              if (showInspector) ...[
                PaneResizer(
                  onDrag: (dx) => app.setPaneWidths(inspector: app.inspectorWidth - dx),
                  onEnd: () => app.setPaneWidths(save: true),
                  onReset: () => app.setPaneWidths(inspector: AppState.defaultInspectorWidth, save: true),
                ),
                SizedBox(
                  width: app.inspectorWidth,
                  child: Inspector(
                    key: ValueKey('inspector-$sel'),
                    ctl: conn.controller(sel),
                    projectPath: conn.projectById(conn.sessions[sel]?.projectId)?.path,
                    onTerminal: running ? () => _toggleTerminal(sel) : null,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _Tabs extends StatelessWidget {
  const _Tabs({
    required this.conn,
    required this.tabs,
    required this.selected,
    required this.onSelect,
    required this.onClose,
    required this.onCloseOthers,
  });
  final ServerConn conn;
  final List<String> tabs;
  final String selected;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onClose;
  final ValueChanged<String> onCloseOthers;

  Future<void> _menu(BuildContext context, String id, Offset at) async {
    final v = await showMenu<String>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      context: context,
      position: menuAt(context, at),
      items: const [
        PopupMenuItem(value: 'close', height: 32, child: Text('닫기')),
        PopupMenuItem(value: 'others', height: 32, child: Text('다른 탭 닫기')),
      ],
    );
    if (v == 'close') onClose(id);
    if (v == 'others') onCloseOthers(id);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      height: 41,
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(left: 8, top: 6),
        children: [
          for (final id in tabs)
            if (conn.sessions[id] case final s?)
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Material(
                  color: id == selected ? p.bg : Colors.transparent,
                  shape: id == selected
                      ? RoundedRectangleBorder(
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                          side: BorderSide(color: p.border),
                        )
                      : const RoundedRectangleBorder(),
                  child: GestureDetector(
                    // Middle-click closes, right-click offers more, as tabs
                    // do in desktop apps.
                    onTertiaryTapUp: (_) => onClose(id),
                    onSecondaryTapUp: (d) => _menu(context, id, d.globalPosition),
                    child: InkWell(
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                      onTap: () => onSelect(id),
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 240),
                        padding: const EdgeInsets.only(left: 12, right: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            StatusIcon(s.state, size: 11),
                            const SizedBox(width: 8),
                            if (s.bypass) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
                            Flexible(
                              child: Text(
                                s.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: id == selected ? p.text : p.muted,
                                  fontWeight: id == selected ? FontWeight.w500 : null,
                                ),
                              ),
                            ),
                            IconBtn(
                              icon: Icons.close,
                              tooltip: '탭 닫기 ($modKey${'W'})',
                              size: 13,
                              onPressed: () => onClose(id),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _LinkDot extends StatelessWidget {
  const _LinkDot(this.status);
  final LinkStatus status;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final (color, tip) = switch (status) {
      LinkStatus.connected => (p.green, '연결됨'),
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
    return Container(
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: connecting ? p.panel2 : Color.alphaBlend(p.redSoft, p.panel),
        border: Border.all(color: connecting ? p.border : p.red.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          if (connecting)
            const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
          else
            Icon(Icons.cloud_off_outlined, size: 16, color: p.red),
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

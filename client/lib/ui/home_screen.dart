import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'add_project_dialog.dart';
import 'inspector.dart';
import 'new_session_dialog.dart';
import 'pair_screen.dart';
import 'palette.dart';
import 'session_view.dart';
import 'settings_screen.dart';
import 'sidebar.dart';
import 'theme.dart';
import 'widgets.dart';

const _wide = 840.0; // sidebar beside the session
const _inspectorWide = 1180.0; // and the inspector too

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

  // App-wide shortcuts, wherever the focus is, but not under a dialog.
  bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent || !mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return false;
    final kb = HardwareKeyboard.instance;
    final mod = isMac ? kb.isMetaPressed : kb.isControlPressed;
    if (!mod || kb.isShiftPressed || kb.isAltPressed) return false;
    switch (e.logicalKey) {
      case LogicalKeyboardKey.keyK:
        _palette();
      case LogicalKeyboardKey.keyN:
        _newSession(null);
      case LogicalKeyboardKey.keyW when _selected != null && _isWide:
        _close(_selected!);
      default:
        return false;
    }
    return true;
  }

  bool get _isWide => MediaQuery.sizeOf(context).width >= _wide;

  void _onAlert(PermissionRequest r) {
    if (!mounted || r.sessionId == _selected || r.sessionId == _phoneOpen) return;
    final s = conn.sessions[r.sessionId];
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${s?.title ?? '세션'}에서 응답을 기다립니다'),
        action: SnackBarAction(label: '열기', onPressed: () => _open(r.sessionId)),
      ),
    );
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
      ).whenComplete(() => _phoneOpen = null);
    }
  }

  void _close(String id) {
    setState(() {
      final i = _tabs.indexOf(id);
      _tabs.remove(id);
      if (_selected == id) _selected = _tabs.isEmpty ? null : _tabs[(i - 1).clamp(0, _tabs.length - 1)];
    });
  }

  Future<void> _newSession(Project? project) async {
    if (!conn.connected) return;
    project ??= conn.projectById(conn.sessions[_selected]?.projectId);
    final id = await showNewSessionDialog(context, conn, project: project);
    if (id != null) _open(id);
  }

  Future<void> _addProject() async {
    final added = await showAddProjectDialog(context, conn);
    if (added != null && added.startSession && mounted) await _newSession(added.project);
  }

  void _settings() => Navigator.push(context, MaterialPageRoute(builder: (_) => SettingsScreen(conn: conn)));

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
    return Focus(
      autofocus: true,
      child: ListenableBuilder(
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
            onAddProject: _addProject,
          );
          if (!_isWide) {
            return Scaffold(appBar: _phoneBar(context), body: sidebar);
          }
          return Scaffold(
            body: Column(
              children: [
                _TopBar(conn: conn, onPalette: _palette, onSettings: _settings),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: 272, child: sidebar),
                      const VerticalDivider(width: 1),
                      Expanded(child: _center(context)),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  PreferredSizeWidget _phoneBar(BuildContext context) {
    return AppBar(
      title: Row(
        children: [
          _LinkDot(conn.status),
          const SizedBox(width: 8),
          Flexible(child: Text(conn.profile.name, overflow: TextOverflow.ellipsis)),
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
    final p = Palette.of(context);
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
        body: '왼쪽에서 세션을 열거나, $modKey${'K'}로 무엇이든 찾을 수 있습니다.',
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
    final showInspector = _inspector && MediaQuery.sizeOf(context).width >= _inspectorWide;
    return Column(
      children: [
        _Tabs(
          conn: conn,
          tabs: _tabs,
          selected: sel,
          onSelect: (id) => setState(() => _selected = id),
          onClose: _close,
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
                  onToggleInspector: MediaQuery.sizeOf(context).width >= _inspectorWide
                      ? () => setState(() => _inspector = !_inspector)
                      : null,
                ),
              ),
              if (showInspector) ...[
                VerticalDivider(width: 1, color: p.border),
                SizedBox(
                  width: 300,
                  child: Inspector(
                    key: ValueKey('inspector-$sel'),
                    ctl: conn.controller(sel),
                    projectPath: conn.projectById(conn.sessions[sel]?.projectId)?.path,
                    onTerminal: conn.sessions[sel]?.running ?? false
                        ? () => openTerminal(context, conn.controller(sel))
                        : null,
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

class _TopBar extends StatelessWidget {
  const _TopBar({required this.conn, required this.onPalette, required this.onSettings});
  final ServerConn conn;
  final VoidCallback onPalette;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final app = AppScope.of(context);
    final tunnel = Uri.tryParse(conn.profile.url)?.host ?? '';
    final waiting = conn.waitingSessions.length;
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Icon(Icons.terminal_rounded, size: 18, color: p.accent),
          const SizedBox(width: 8),
          const Text('remote-cl', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
          const SizedBox(width: 14),
          PopupMenuButton<String>(
            tooltip: '서버',
            onSelected: (v) {
              if (v == '+') {
                Navigator.push(context, MaterialPageRoute(builder: (_) => const PairScreen()));
              } else {
                app.select(app.servers.firstWhere((s) => s.serverId == v));
              }
            },
            itemBuilder: (_) => [
              for (final s in app.servers)
                CheckedPopupMenuItem(
                  value: s.serverId,
                  checked: s.serverId == conn.profile.serverId,
                  child: Text(s.name),
                ),
              const PopupMenuDivider(),
              const PopupMenuItem(value: '+', child: Text('서버 추가…')),
            ],
            child: Container(
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: p.panel2,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  _LinkDot(conn.status),
                  const SizedBox(width: 8),
                  Text(conn.profile.name),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 220),
                    child: Text(
                      '· $tunnel',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.muted),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.expand_more, size: 15, color: p.muted),
                ],
              ),
            ),
          ),
          const Spacer(),
          InkWell(
            onTap: onPalette,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              width: 420,
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: p.panel2,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(Icons.search, size: 15, color: p.muted),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('세션, 프로젝트, 명령 검색', style: TextStyle(color: p.muted)),
                  ),
                  Kbd('${modKey}K'),
                ],
              ),
            ),
          ),
          const Spacer(),
          if (waiting > 0)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Tooltip(
                message: '응답을 기다리는 세션 $waiting개',
                child: Pill('$waiting', color: p.amber, icon: const StatusIcon(SessionState.waiting, size: 11)),
              ),
            ),
          IconBtn(icon: Icons.settings_outlined, tooltip: '설정', onPressed: onSettings),
        ],
      ),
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
  });
  final ServerConn conn;
  final List<String> tabs;
  final String selected;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onClose;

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
                  Text(
                    conn.error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
              ],
            ),
          ),
          if (!rejected && !connecting) TextButton(onPressed: conn.wake, child: const Text('다시 시도')),
          TextButton(
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PairScreen())),
            child: Text(rejected ? '다시 페어링' : '새 링크'),
          ),
        ],
      ),
    );
  }
}

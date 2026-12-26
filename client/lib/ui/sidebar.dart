// The left column: new session, sessions waiting for an answer, the
// project tree and scratch sessions — each with its state at a glance.

import 'package:flutter/gestures.dart';

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/models.dart';
import '../platform/reveal.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'do_not_disturb.dart';
import 'agent_icon.dart';
import 'jobs.dart';
import 'plugin_view.dart';
import 'shells.dart';
import 'files_screen.dart';
import 'history_screen.dart';
import 'share_dialog.dart';
import 'theme.dart';
import 'server_stats.dart';
import 'usage.dart';
import 'widgets.dart';
import '../platform/os.dart';

class Sidebar extends StatefulWidget {
  const Sidebar({
    super.key,
    required this.conn,
    required this.selected,
    required this.onOpen,
    required this.onNewSession,
    required this.onNewScratch,
    required this.onAddProject,
  });
  final ServerConn conn;
  final String? selected;
  final void Function(String id) onOpen;
  final void Function(Project? project) onNewSession;
  final VoidCallback onNewScratch;
  final VoidCallback onAddProject;

  @override
  State<Sidebar> createState() => _SidebarState();
}

class _SidebarState extends State<Sidebar> {
  // Projects the user folded or unfolded; others follow their activity.
  // Remembered by the connection, so switching servers and back finds
  // the projects folded as they were.
  late final Map<String, bool> _open =
      widget.conn.memory.putIfAbsent('sidebar.open', () => <String, bool>{}) as Map<String, bool>;
  bool get _showArchived => widget.conn.memory['sidebar.archived'] == true;
  bool get _showScratch => widget.conn.memory['sidebar.scratch'] != false;
  set _showScratch(bool v) => widget.conn.memory['sidebar.scratch'] = v;

  /// Rows a folded list shows however few are running, before the fade.
  static const _leastShown = 3;

  /// Sessions whose Claude runs first, the stopped ones after, so a list
  /// can fold the stopped ones away.
  static List<SessionInfo> _runningFirst(List<SessionInfo> list) => [
    ...list.where((s) => s.running),
    ...list.where((s) => !s.running),
  ];

  /// A project's sessions under its row: those running and its shells,
  /// then the stopped ones fading into "N개 더 보기".
  List<_Item> _projectItems(Project pr, List<SessionInfo> sessions, List<ShellInfo> shells) {
    final conn = widget.conn;
    if (sessions.isEmpty && shells.isEmpty) {
      return [
        (
          extent: _hintExtent,
          build: () => Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 10),
              child: Text('세션 없음', style: TextStyle(fontSize: 12, color: Palette.of(context).muted)),
            ),
          ),
        ),
      ];
    }
    final running = sessions.where((s) => s.running).toList();
    final shellExtent = smallControlHeight + 6;
    return _clamp('project.${pr.id}', math.max(running.length + shells.length, _leastShown), [
      for (final s in running) _rowItem(s),
      for (final sh in shells) (extent: shellExtent, build: () => ShellRow(conn: conn, shell: sh, title: pr.name)),
      for (final s in sessions.where((s) => !s.running)) _rowItem(s),
    ]);
  }

  _Item _rowItem(SessionInfo s) => (extent: rowHeight, build: () => _row(s));

  /// Lists opened past their fold ("N개 더 보기"), by id. Kept by the
  /// connection, so another server's lists stay as they were there.
  Set<String> get _more => widget.conn.memory.putIfAbsent('sidebar.more', () => <String>{}) as Set<String>;

  /// [rows] folded as [ClampedColumn] folds them: [visible] rows, one
  /// fading, then "N개 더 보기"; opened, all of them and "접기". Rows are
  /// built only as they scroll into view (see [_list]), so a list of
  /// thousands opens as quickly as one of ten.
  List<_Item> _clamp(String id, int visible, List<_Item> rows) {
    // The faded row and the button cost more than one row would.
    if (rows.length <= visible + 1) return rows;
    if (_more.contains(id)) {
      // What folding keeps (the rows shown and the faded one) and takes away.
      final kept = rows.take(visible + 1).fold<double>(0, (a, r) => a + r.extent);
      final removed = rows.skip(visible + 1).fold<double>(0, (a, r) => a + r.extent);
      _opened[id] = (kept: kept, removed: removed, total: kept + removed + _moreExtent);
      return [...rows, (extent: _moreExtent, build: () => MoreButton(label: '접기', up: true, onTap: () => _fold(id)))];
    }
    final faded = rows[visible];
    return [
      ...rows.take(visible),
      (extent: faded.extent, build: () => _Faded(child: faded.build())),
      (
        extent: _moreExtent,
        build: () =>
            MoreButton(label: '${rows.length - visible}개 더 보기', up: false, onTap: () => setState(() => _more.add(id))),
      ),
    ];
  }

  /// The lists opened past their fold in this build: the height of what
  /// folding keeps, of what it takes away, and of the whole list.
  final _opened = <String, ({double kept, double removed, double total})>{};

  /// How far each opened list's top has scrolled above the view, as last
  /// laid out.
  final _listScroll = <String, double>{};

  /// The opened list running past the bottom of the view, whose "접기"
  /// floats there: its own is out of sight below.
  final _float = ValueNotifier<String?>(null);

  final _scroll = ScrollController();

  /// Folds list [id], keeping the view on it: rows folded away above the
  /// view's top would otherwise leave it far down the sidebar.
  void _fold(String id) {
    final o = _opened[id];
    setState(() => _more.remove(id));
    if (_float.value == id) _float.value = null;
    if (o == null || !_scroll.hasClients) return;
    final shift = ((_listScroll[id] ?? 0) - o.kept).clamp(0.0, o.removed);
    final pos = _scroll.position;
    if (shift > 0) pos.jumpTo(math.max(pos.minScrollExtent, pos.pixels - shift));
  }

  /// List [id]'s rows as a sliver; opened, it also tells whether it runs
  /// past the bottom of the view, for its "접기" to float there.
  Widget _list(String id, List<_Item> items) {
    final sliver = _lazy(items);
    final o = _opened[id];
    if (o == null) return sliver;
    return SliverLayoutBuilder(
      builder: (context, c) {
        _listScroll[id] = c.scrollOffset + c.overlap;
        // In view down to the bottom and on past it, with enough of it
        // showing for a button over it to make sense.
        final crossing =
            c.remainingPaintExtent > 0 &&
            o.total - c.scrollOffset > c.remainingPaintExtent + 0.5 &&
            (c.scrollOffset > 0 || c.remainingPaintExtent > _moreExtent * 2);
        if (crossing != (_float.value == id)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            if (crossing) {
              _float.value = id;
            } else if (_float.value == id) {
              _float.value = null;
            }
          });
        }
        // The same sliver each time: a scroll lays it out again, and
        // only its rows coming into view are built.
        return sliver;
      },
    );
  }

  /// Fixed-height rows built only near the view.
  static Widget _lazy(List<_Item> items) => SliverVariedExtentList.builder(
    itemCount: items.length,
    itemExtentBuilder: (i, _) => i < items.length ? items[i].extent : null,
    itemBuilder: (context, i) => items[i].build(),
  );

  // The projects as last laid out: which of them were built, for which
  // build of the sidebar.
  int _generation = 0;
  (int, int, int)? _projectsBuiltFor;
  Widget? _projectsBuilt;

  /// The project tree: each project's row stays at the top while its
  /// sessions scroll under it, until the next project's pushes it away.
  /// Only the projects near the view are built; the rest are space of
  /// their known height, so hundreds of projects cost what a few do.
  Widget _projects(List<_ProjectGroup> groups, double gutter, double indent) {
    final p = Palette.of(context);
    final header = groupRowHeight;
    final starts = <double>[];
    var total = 0.0;
    for (final g in groups) {
      starts.add(total);
      total += g.extent(header);
    }
    final generation = ++_generation;
    Widget group(_ProjectGroup g) => SliverMainAxisGroup(
      key: ValueKey(g.project.id),
      slivers: [
        SliverPersistentHeader(
          pinned: true,
          delegate: _PinnedRow(height: header, color: p.panel, gutter: gutter, child: g.header),
        ),
        if (g.open)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(indent, 0, gutter, 0),
            sliver: _list('project.${g.project.id}', g.items),
          ),
      ],
    );
    return SliverLayoutBuilder(
      builder: (context, c) {
        // What the view and its cache hold, in this sliver's own terms.
        final from = c.scrollOffset + c.cacheOrigin, to = from + c.remainingCacheExtent;
        var a = 0;
        while (a < groups.length && starts[a] + groups[a].extent(header) <= from) {
          a++;
        }
        var b = a;
        while (b < groups.length && starts[b] < to) {
          b++;
        }
        final key = (generation, a, b);
        if (key == _projectsBuiltFor && _projectsBuilt != null) return _projectsBuilt!;
        // A project gone from the view takes its floating "접기" along.
        final f = _float.value;
        if (f != null && f.startsWith('project.') && !groups.sublist(a, b).any((g) => f == 'project.${g.project.id}')) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _float.value == f) _float.value = null;
          });
        }
        final before = a < groups.length ? starts[a] : total;
        final after = b < groups.length ? total - starts[b] : 0.0;
        _projectsBuiltFor = key;
        return _projectsBuilt = SliverMainAxisGroup(
          slivers: [
            if (before > 0)
              SliverToBoxAdapter(
                key: const ValueKey('before'),
                child: SizedBox(height: before),
              ),
            for (var i = a; i < b; i++) group(groups[i]),
            if (after > 0)
              SliverToBoxAdapter(
                key: const ValueKey('after'),
                child: SizedBox(height: after),
              ),
          ],
        );
      },
    );
  }

  set _showArchived(bool v) => widget.conn.memory['sidebar.archived'] = v;

  // Sessions picked for a bulk action: ⌘/Ctrl-click toggles, Shift-click
  // and dragging across rows pick a range, a long press starts on phones.
  final Set<String> _picked = {};
  String? _bulkAction;
  String? _anchor;
  String? _dragFrom;

  /// Session rows top to bottom, as last built; ranges follow it.
  List<String> _order = [];

  static bool get _toggleKey =>
      Os.macKeys ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;

  void _pickRange(String from, String to) {
    final a = _order.indexOf(from), b = _order.indexOf(to);
    if (a < 0 || b < 0) return;
    _picked
      ..clear()
      ..addAll(_order.sublist(a < b ? a : b, (a < b ? b : a) + 1));
  }

  void _tap(String id) {
    if (_bulkAction != null) return;
    if (HardwareKeyboard.instance.isShiftPressed) {
      setState(() => _pickRange(_anchor ?? widget.selected ?? id, id));
    } else if (_toggleKey || (!isDesktop && _picked.isNotEmpty)) {
      setState(() {
        if (_picked.isEmpty && widget.selected != null && isDesktop) _picked.add(widget.selected!);
        if (!_picked.remove(id)) _picked.add(id);
        _anchor = id;
      });
    } else {
      setState(() {
        _picked.clear();
        _anchor = id;
      });
      widget.onOpen(id);
    }
  }

  Widget _row(SessionInfo s) => Listener(
    onPointerDown: (e) {
      if (_bulkAction != null) return;
      if (e.kind == PointerDeviceKind.mouse && e.buttons == kPrimaryMouseButton && !_toggleKey) _dragFrom = s.id;
    },
    child: MouseRegion(
      onEnter: (e) {
        if (_bulkAction == null && _dragFrom != null && e.buttons == kPrimaryMouseButton) {
          setState(() {
            _pickRange(_dragFrom!, s.id);
            _anchor = _dragFrom;
          });
        }
      },
      child: SessionRow(
        s: s,
        selected: s.id == widget.selected,
        picked: _picked.contains(s.id),
        onTap: () => _tap(s.id),
        onLongPress: isDesktop || _bulkAction != null ? null : () => setState(() => _picked.add(s.id)),
        onMenu: (at) {
          if (_bulkAction != null) return;
          if (_picked.length > 1 && _picked.contains(s.id)) {
            _bulkMenu(at);
          } else {
            _sessionMenu(s, at);
          }
        },
        badge: widget.conn.badgeOf(s),
        badgeLabel: widget.conn.badgeLabelOf(s),
      ),
    ),
  );

  List<SessionInfo> get _pickedSessions => [
    for (final id in _order)
      if (_picked.contains(id) && widget.conn.sessions[id] != null) widget.conn.sessions[id]!,
  ];

  Future<void> _bulkMenu(Offset at) async {
    final v = await showAppMenu<String>(context, at: at, [
      if (_pickedSessions.any((s) => s.running)) menuItem('stop', '세션 멈추기'),
      menuItem('archive', '보관'),
      const PopupMenuDivider(),
      menuItem('delete', '삭제…', color: Palette.of(context).red),
    ]);
    if (v != null) await _bulk(v);
  }

  Future<void> _bulk(String action) async {
    if (!mounted || _bulkAction != null) return;
    final conn = widget.conn;
    final list = _pickedSessions;
    if (list.isEmpty) return;
    if (action == 'delete') {
      final ok = await confirmAction(
        context,
        title: '세션 ${list.length}개를 삭제할까요?',
        body: list.any((s) => s.scratch) ? '임시 세션은 임시 폴더와 그 안의 파일도 함께 삭제됩니다.' : 'Halyard 목록에서 지웁니다.',
        confirm: '삭제',
        destructive: true,
      );
      if (!ok) return;
    }
    if (!mounted || _bulkAction != null || widget.conn != conn) return;
    setState(() {
      _bulkAction = action;
      _dragFrom = null;
    });
    try {
      final completed = await guard(context, () async {
        for (final s in list) {
          final ctl = conn.controller(s.id);
          switch (action) {
            case 'stop':
              if (s.running) await ctl.kill();
            case 'archive':
              if (!s.archived) await ctl.archive(true);
            case 'delete':
              await ctl.delete();
          }
        }
        return true;
      });
      if (mounted && completed == true) _picked.clear();
    } finally {
      if (mounted) setState(() => _bulkAction = null);
    }
  }

  Future<void> _sessionMenu(SessionInfo s, Offset at) async {
    final ctl = widget.conn.controller(s.id);
    if (widget.conn.isGuest) {
      widget.onOpen(s.id);
      return;
    }
    final plugins = PluginMenu(widget.conn, 'session.contextMenu', {'sessionId': s.id});
    final v = await showAppMenu<String>(context, at: at, [
      menuItem('open', '열기'),
      ...plugins.items,
      if (widget.conn.canShare) menuItem('share', '공유…', checked: widget.conn.sharesOf(s.id).isNotEmpty),
      menuItem('rename', '이름 바꾸기…'),
      if (s.running)
        menuItem('stop', '${agentName(widget.conn, s.agent, short: true)} 멈추기')
      else if (!s.fresh)
        menuItem('resume', '재개'),
      menuItem('doNotDisturb', '방해 금지…', checked: muteActive(s.muteUntil), enabled: widget.conn.connected),
      menuItem('archive', s.archived ? '보관 해제' : '보관'),
      const PopupMenuDivider(),
      if (s.cwd.isNotEmpty && widget.conn.profile.local && fileManagerName != null)
        menuItem('reveal', '$fileManagerName에서 열기'),
      if (s.cwd.isNotEmpty) menuItem('copyPath', '경로 복사'),
      const PopupMenuDivider(),
      menuItem('delete', '삭제…', color: Palette.of(context).red),
    ]);
    if (!mounted || v == null || plugins.open(context, v)) return;
    switch (v) {
      case 'reveal':
        await openInFileManager(context, s.cwd);
      case 'copyPath':
        await copyPath(context, s.cwd);
      case 'open':
        widget.onOpen(s.id);
      case 'share':
        await showShareDialog(context, widget.conn, targetId: s.id, project: false, title: s.title);
      case 'rename':
        final t = await promptText(context, title: '세션 이름 바꾸기', initial: s.title);
        if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
      case 'stop':
        await guard(context, ctl.kill);
      case 'resume':
        await guard(context, ctl.resume);
      case 'doNotDisturb':
        await editMute(
          context,
          name: s.title,
          until: s.muteUntil,
          set: (minutes) => widget.conn.setMute('session', minutes, id: s.id),
        );
      case 'archive':
        await guard(context, () => ctl.archive(!s.archived));
      case 'delete':
        final ok = await confirmAction(
          context,
          title: '이 세션을 삭제할까요?',
          body: s.scratch ? '임시 폴더와 그 안의 파일도 함께 삭제됩니다.' : 'Halyard 목록에서 지웁니다.',
          confirm: '삭제',
          destructive: true,
        );
        if (ok && mounted) await guard(context, ctl.delete);
    }
  }

  Widget _bulkBar(BuildContext context) {
    final p = Palette.of(context);
    final busy = _bulkAction != null;
    final running = _bulkAction == 'stop' || _pickedSessions.any((s) => s.running);

    IconBtn actionButton(String action, IconData icon, String label, String progressLabel, {Color? color}) {
      final loading = _bulkAction == action;
      return IconBtn(
        icon: icon,
        tooltip: loading ? progressLabel : label,
        color: busy ? null : color,
        loading: loading,
        onPressed: busy ? null : () => _bulk(action),
      );
    }

    return CallbackShortcuts(
      bindings: {
        if (!busy) const SingleActivator(LogicalKeyboardKey.escape): () => setState(_picked.clear),
      },
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
        decoration: BoxDecoration(
          color: p.panel2,
          border: Border(top: BorderSide(color: p.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text('${_picked.length}개 선택됨', style: const TextStyle(fontWeight: FontWeight.w500)),
            ),
            if (running) actionButton('stop', Icons.stop_circle_outlined, '세션 멈추기', '세션 멈추는 중'),
            actionButton('archive', Icons.archive_outlined, '보관', '보관 중'),
            actionButton('delete', Icons.delete_outline, '삭제…', '삭제 중', color: p.red),
            IconBtn(icon: Icons.close, tooltip: '선택 해제', onPressed: busy ? null : () => setState(_picked.clear)),
          ],
        ),
      ),
    );
  }

  bool _isOpen(Project p, List<SessionInfo> sessions) =>
      _open[p.id] ?? (sessions.any((s) => s.running) || sessions.any((s) => s.id == widget.selected));

  /// Rebuilds on the connection's changes itself, so whoever holds the
  /// sidebar need not rebuild for them.
  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.conn.addListener(_changed);
  }

  @override
  void didUpdateWidget(Sidebar old) {
    super.didUpdateWidget(old);
    if (old.conn != widget.conn) {
      old.conn.removeListener(_changed);
      widget.conn.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.conn.removeListener(_changed);
    _float.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final conn = widget.conn;
    // A phone's width: the gutters give the rows more of it.
    final compact = isPhoneWidth(context);
    final gutter = compact ? 4.0 : 8.0;
    _opened.clear();
    // Every list's sessions sorted once a build: the build runs on every
    // push, and sorting each project's sessions for each use of them cost
    // seconds with hundreds of projects.
    final unknownTime = DateTime(0);
    int recent(SessionInfo a, SessionInfo b) =>
        (b.lastActiveAt ?? unknownTime).compareTo(a.lastActiveAt ?? unknownTime);
    final byProject = <String, List<SessionInfo>>{};
    final scratch = <SessionInfo>[], archived = <SessionInfo>[], waiting = <SessionInfo>[];
    for (final s in conn.sessions.values) {
      if (s.state == SessionState.waiting) waiting.add(s);
      if (s.archived) {
        archived.add(s);
        continue;
      }
      if (s.scratch) scratch.add(s);
      if (s.projectId case final id?) (byProject[id] ??= []).add(s);
    }
    scratch.sort(recent);
    archived.sort(recent);
    for (final l in byProject.values) {
      l.sort(recent);
    }
    // The one waiting longest first: the cards shown stay put as more come.
    waiting.sort((a, b) => recent(b, a));
    final projectById = {for (final pr in conn.projects) pr.id: pr};
    // The project whose sessions were active most recently first; one with
    // none goes by when it was added.
    DateTime at(Project pr) => byProject[pr.id]?.first.lastActiveAt ?? pr.createdAt ?? unknownTime;
    final projects = [...conn.projects]..sort((a, b) => at(b).compareTo(at(a)));
    // Jobs waiting for an answer first, then those still going.
    final jobs = conn.recentJobs;
    final sortedJobs = [
      ...jobs.where((j) => j.needsYou),
      ...jobs.where((j) => !j.needsYou && !j.done),
      ...jobs.where((j) => !j.needsYou && j.done),
    ];
    final app = AppScope.of(context);
    final shellsByProject = <String, List<ShellInfo>>{};
    for (final shell in conn.shells) {
      if (shell.projectId case final id?) (shellsByProject[id] ??= []).add(shell);
    }
    final groups = <_ProjectGroup>[];
    for (final pr in projects) {
      final sessions = byProject[pr.id] ?? const <SessionInfo>[];
      final open = _isOpen(pr, sessions);
      groups.add(
        _ProjectGroup(
          project: pr,
          sessions: sessions,
          open: open,
          items: open ? _projectItems(pr, sessions, shellsByProject[pr.id] ?? const []) : const [],
          header: _ProjectRow(
            conn: conn,
            project: pr,
            sessions: sessions,
            open: open,
            onToggle: (v) => setState(() => _open[pr.id] = v),
            onNew: () => widget.onNewSession(pr),
            onOpenSession: widget.onOpen,
          ),
        ),
      );
    }
    _order = [
      for (final g in groups)
        if (g.open) ..._runningFirst(g.sessions).map((s) => s.id),
      if (_showScratch) ..._runningFirst(scratch).map((s) => s.id),
    ];
    final shown = _order.toSet();
    if (_bulkAction == null) _picked.removeWhere((id) => !shown.contains(id));
    final anyOpen = groups.any((g) => g.open);
    final archivedItems = !_showArchived
        ? const <_Item>[]
        : _clamp('archived', 8, [
            for (final s in archived)
              (
                extent: rowHeight,
                build: () => SessionRow(
                  s: s,
                  selected: s.id == widget.selected,
                  onTap: () => widget.onOpen(s.id),
                  onMenu: (at) => _sessionMenu(s, at),
                  subtitle: s.scratch ? '임시' : projectById[s.projectId]?.name,
                  badge: conn.badgeOf(s),
                  badgeLabel: conn.badgeLabelOf(s),
                  action: AsyncActionButton(
                    action: () => guard(context, () => conn.controller(s.id).archive(false)),
                    builder: (onPressed, loading) => IconBtn(
                      icon: Icons.unarchive_outlined,
                      tooltip: '보관 해제',
                      size: 14,
                      onPressed: onPressed,
                      loading: loading,
                    ),
                  ),
                ),
              ),
          ]);
    // A Material, not a coloured Container: the rows' hover ink paints on
    // it, where a Container's colour would cover it.
    return Material(
      color: p.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: compact ? const EdgeInsets.fromLTRB(6, 6, 6, 4) : const EdgeInsets.fromLTRB(8, 10, 8, 6),
            child: FilledButton(
              onPressed: conn.connected && conn.canCreate ? () => widget.onNewSession(null) : null,
              child: LayoutBuilder(
                builder: (context, box) {
                  // The shortcut only where it fits beside the label.
                  final kbd = isDesktop && box.maxWidth >= 40 + 100 * MediaQuery.textScalerOf(context).scale(1);
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.add, size: 16),
                      const SizedBox(width: 6),
                      const Flexible(
                        child: Text('새 세션', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                      ),
                      if (kbd) ...[const SizedBox(width: 8), Kbd('${modKey}N', color: p.onAccent)],
                    ],
                  );
                },
              ),
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                // A short sidebar folds the lists above the projects sooner,
                // so the projects are still in sight below them.
                final short = box.maxHeight < 600;
                return Listener(
                  onPointerUp: (_) => _dragFrom = null,
                  onPointerCancel: (_) => _dragFrom = null,
                  child: Stack(
                    children: [
                      RefreshIndicator(
                        onRefresh: () => guard(context, conn.refresh),
                        child: CustomScrollView(
                          controller: _scroll,
                          slivers: [
                            SliverPadding(
                              padding: EdgeInsets.fromLTRB(gutter, compact ? 2 : 4, gutter, 0),
                              sliver: SliverList.list(
                                children: [
                                  if (conn.isGuest)
                                    Container(
                                      margin: const EdgeInsets.fromLTRB(4, 2, 4, 10),
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: p.amberSoft,
                                        border: Border.all(color: p.amberLine),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        '손님으로 접속 중입니다. 공유받은 세션만 보이고, 서버의 다른 것은 쓸 수 없습니다.',
                                        style: TextStyle(fontSize: 12, color: p.amber),
                                      ),
                                    ),
                                  for (final view in PluginView.at(conn, 'sidebar'))
                                    view.sidebarTile(context, conn),
                                  if (waiting.isNotEmpty) ...[
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                                      child: SectionLabel('응답 필요 · ${waiting.length}', color: p.amber),
                                    ),
                                    // The rest fold away: dozens waiting at once
                                    // would push the projects screens down.
                                    ClampedColumn(
                                      id: 'sidebar.waiting',
                                      visible: short ? 2 : 4,
                                      children: [
                                        for (final s in waiting)
                                          _NeedsYou(
                                            s: s,
                                            project: projectById[s.projectId]?.name ?? '임시',
                                            onTap: () => widget.onOpen(s.id),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  if (jobs.isNotEmpty) ...[
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                                      child: Tooltip(
                                        message: 'claude --bg, /background로 띄운 세션입니다. 누르면 터미널로 엽니다.',
                                        child: SectionLabel('백그라운드 에이전트 · ${jobs.length}'),
                                      ),
                                    ),
                                    // Those waiting for an answer never fold away.
                                    ClampedColumn(
                                      id: 'sidebar.jobs',
                                      visible: math.max(short ? 2 : 3, jobs.where((j) => j.needsYou).length),
                                      children: [
                                        for (final j in sortedJobs)
                                          JobRow(
                                            job: j,
                                            onTap: () => showJobTerminal(context, conn, j),
                                            onRemove: () => removeJob(context, conn, j),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(6, 4, 0, 2),
                                    child: SectionLabel(
                                      '프로젝트',
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (projects.isNotEmpty)
                                            IconBtn(
                                              icon: anyOpen ? Icons.unfold_less : Icons.unfold_more,
                                              tooltip: anyOpen ? '프로젝트 모두 접기' : '프로젝트 모두 펼치기',
                                              size: 14,
                                              onPressed: () => setState(() {
                                                for (final pr in projects) {
                                                  _open[pr.id] = !anyOpen;
                                                }
                                              }),
                                            ),
                                          IconBtn(
                                            icon: Icons.add,
                                            tooltip: '프로젝트 추가',
                                            size: 14,
                                            onPressed: conn.connected && !conn.isGuest ? widget.onAddProject : null,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (conn.projects.isEmpty && conn.connected)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                      child: Text(
                                        '서버의 폴더를 추가하거나 GitHub 저장소를 clone하세요.',
                                        style: TextStyle(fontSize: 12, color: p.muted),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            _projects(groups, gutter, compact ? 14 : 20),
                            // A guest has scratch sessions only if one was shared.
                            if (!conn.isGuest || scratch.isNotEmpty)
                            SliverPadding(
                              padding: EdgeInsets.fromLTRB(gutter, compact ? 6 : 10, gutter, 0),
                              sliver: SliverList.list(
                                children: [
                                  FoldHeader(
                                    title: '임시 세션',
                                    open: _showScratch,
                                    onToggle: () => setState(() => _showScratch = !_showScratch),
                                    trailing: IconBtn(
                                      icon: Icons.add,
                                      tooltip: '새 임시 세션',
                                      size: 14,
                                      onPressed: conn.connected && !conn.isGuest ? widget.onNewScratch : null,
                                    ),
                                  ),
                                  if (_showScratch && scratch.isEmpty)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                      child: Text(
                                        '프로젝트 없이 임시 폴더에서 바로 시작합니다.',
                                        style: TextStyle(fontSize: 12, color: p.muted),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (_showScratch)
                              SliverPadding(
                                padding: EdgeInsets.symmetric(horizontal: gutter),
                                sliver: _list(
                                  'scratch',
                                  _clamp(
                                    'scratch',
                                    math.max(scratch.where((s) => s.running).length, _leastShown),
                                    _runningFirst(scratch).map(_rowItem).toList(),
                                  ),
                                ),
                              ),
                            if (archived.isNotEmpty) ...[
                              SliverPadding(
                                padding: EdgeInsets.fromLTRB(gutter, compact ? 6 : 10, gutter, 0),
                                sliver: SliverToBoxAdapter(
                                  child: FoldHeader(
                                    title: '보관함 · ${archived.length}',
                                    open: _showArchived,
                                    onToggle: () => setState(() => _showArchived = !_showArchived),
                                  ),
                                ),
                              ),
                              // Eight, then the rest fading into "더 보기".
                              if (_showArchived)
                                SliverPadding(
                                  padding: EdgeInsets.symmetric(horizontal: gutter),
                                  sliver: _list('archived', archivedItems),
                                ),
                            ],
                            SliverToBoxAdapter(child: SizedBox(height: compact ? 8 : 12)),
                          ],
                        ),
                      ),
                      // An opened list's "접기", over its rows at the bottom of
                      // the view while its own is out of sight below.
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 6,
                        child: ValueListenableBuilder(
                          valueListenable: _float,
                          builder: (context, id, _) => id == null
                              ? const SizedBox.shrink()
                              : Center(
                                  child: MoreButton(label: '접기', up: true, floating: true, onTap: () => _fold(id)),
                                ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          if (_picked.length > 1 || (!isDesktop && _picked.isNotEmpty)) _bulkBar(context),
          UsageFooter(
            conn: conn,
            agent: widget.selected == null ? null : (conn.sessions[widget.selected]?.agent ?? 'claude'),
            account: conn.sessions[widget.selected]?.account,
          ),
          DeviceFooter(
            conn: conn,
            deviceName: app.deviceName,
            padding: compact ? const EdgeInsets.fromLTRB(10, 6, 10, 8) : const EdgeInsets.fromLTRB(14, 8, 14, 10),
          ),
        ],
      ),
    );
  }
}

/// A row of a lazily built list: its height, fixed so the list can place
/// the rows it has not built, and how to build it.
typedef _Item = ({double extent, Widget Function() build});

/// [MoreButton]'s height under a list.
const _moreExtent = 26.0;

/// "세션 없음" under an empty project.
const _hintExtent = 24.0;

/// A project in the tree: its row, and the rows under it when open.
class _ProjectGroup {
  _ProjectGroup({
    required this.project,
    required this.sessions,
    required this.open,
    required this.items,
    required this.header,
  });
  final Project project;
  final List<SessionInfo> sessions;
  final bool open;
  final List<_Item> items;
  final Widget header;

  late final double _rows = items.fold<double>(0, (a, r) => a + r.extent);
  double extent(double header) => header + _rows;
}

/// The row a folded list shows fading into its "더 보기": still a row, it
/// hovers and opens like the others.
class _Faded extends StatelessWidget {
  const _Faded({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (r) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.white, Color(0x00FFFFFF)],
        stops: [0.05, 1],
      ).createShader(r),
      child: child,
    ),
  );
}

class _NeedsYou extends StatelessWidget {
  const _NeedsYou({required this.s, required this.project, required this.onTap});
  final SessionInfo s;

  /// Its project's name, or 임시.
  final String project;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final req = s.pending.firstOrNull;
    final what = switch (req?.kind) {
      'question' => '질문에 답해 주세요',
      'trust' => '폴더 신뢰 확인',
      _ => '${req?.toolName ?? '도구'} 허용 요청',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: Color.alphaBlend(p.amberSoft, p.panel),
        shape: RoundedRectangleBorder(
          borderRadius: rowRadius,
          side: BorderSide(color: p.amberLine),
        ),
        child: InkWell(
          borderRadius: rowRadius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                const StatusIcon(SessionState.waiting),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                      Text(
                        '$project · $what',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.muted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A session in the tree: state icon, title, and its state or age.
class SessionRow extends StatelessWidget {
  const SessionRow({
    super.key,
    required this.s,
    required this.selected,
    required this.onTap,
    this.picked = false,
    this.onLongPress,
    this.onMenu,
    this.subtitle,
    this.action,
    this.badge,
    this.badgeLabel,
  });
  final SessionInfo s;
  final bool selected;
  final VoidCallback onTap;

  /// Part of a multi-selection.
  final bool picked;
  final VoidCallback? onLongPress;

  /// Opens the context menu at the pointer or below the touch button.
  final void Function(Offset at)? onMenu;

  /// Where the session lives, shown after the title (archived sessions).
  final String? subtitle;

  /// A button at the end of the row.
  final Widget? action;

  /// What marks the session's Claude account on its icon (AgentIcon.badge).
  final String? badge, badgeLabel;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final stopped = s.state == SessionState.exited;
    final trailing = switch (s.state) {
      SessionState.waiting => Pill('응답 필요', color: p.amber),
      SessionState.working || SessionState.starting => Text(
        StatusIcon.label(s.state),
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: p.accent),
      ),
      SessionState.idle when s.agentsOnly => Text(
        '에이전트 ${s.runningAgents + s.runningWorkflows}',
        style: TextStyle(fontSize: 11, color: p.accent),
      ),
      _ => Text(relativeTime(s.lastActiveAt), style: TextStyle(fontSize: 11, color: p.muted)),
    };
    // On hover, a moment later: the whole title and what the session is
    // doing, for rows too narrow to show them.
    return HoverTile(
      chevron: false,
      selected: selected,
      fill: picked ? p.accentSoft : null,
      height: rowHeight,
      padding: const EdgeInsets.symmetric(horizontal: rowInset),
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapUp: onMenu == null ? null : (d) => onMenu!(d.globalPosition),
      tooltip: [
        s.displayTitle,
        [
          StatusIcon.label(s.state, agents: s.agentsOnly),
          if (!s.claude) s.agent!,
          ?subtitle,
          if (s.bypass) '권한 건너뛰기',
          if (s.worktree != null) s.branch ?? s.worktree!,
          '마지막 활동 ${relativeTime(s.lastActiveAt)}',
        ].join(' · '),
      ].join('\n'),
      child: LayoutBuilder(
        builder: (context, box) {
          // A narrow sidebar: the marks give way to the title (the tooltip
          // still tells them), and the row's button always keeps its room.
          final roomy = box.maxWidth >= _roomyRow;
          return Row(
            children: [
              StatusIcon(s.state, agents: s.agentsOnly),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  s.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: stopped ? p.muted : p.text),
                ),
              ),
              const SizedBox(width: 6),
              if (subtitle != null) ...[
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: math.min(90, box.maxWidth * 0.25)),
                  child: Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: p.muted),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              if (roomy) ...[
                if (s.bypass) ...[const BypassMark(size: 11), const SizedBox(width: 4)],
                AgentIcon(s.agent ?? 'claude', size: 13, badge: badge, badgeLabel: badgeLabel),
                const SizedBox(width: 4),
                if (s.worktree != null) ...[
                  Tooltip(
                    message: s.branch ?? '',
                    child: Icon(Icons.call_split, size: 12, color: p.muted),
                  ),
                  const SizedBox(width: 4),
                ],
              ],
              if (s.muteUntil != 0) MuteStatusIcon(until: s.muteUntil),
              trailing,
              if (action != null) ...[const SizedBox(width: 2), action!],
              if (!isDesktop && onMenu != null)
                Builder(
                  builder: (buttonContext) => IconBtn(
                    icon: Icons.more_horiz,
                    tooltip: '세션 메뉴',
                    boxSize: 44,
                    onPressed: () {
                      final box = buttonContext.findRenderObject()! as RenderBox;
                      onMenu!(box.localToGlobal(box.size.bottomLeft(Offset.zero)));
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  /// A row's content narrower than this (a sidebar under about 240px)
  /// drops its marks.
  static const _roomyRow = 210.0;
}

class _ProjectRow extends StatelessWidget {
  const _ProjectRow({
    required this.conn,
    required this.project,
    required this.sessions,
    required this.open,
    required this.onToggle,
    required this.onNew,
    required this.onOpenSession,
  });
  final ServerConn conn;
  final Project project;

  /// Its sessions, as the sidebar sorted them.
  final List<SessionInfo> sessions;
  final bool open;
  final ValueChanged<bool> onToggle;
  final VoidCallback onNew;
  final void Function(String) onOpenSession;

  Future<void> _menu(BuildContext context, String v) async {
    switch (v) {
      case 'reveal':
        await openInFileManager(context, project.path);
      case 'copyPath':
        await copyPath(context, project.path);
      case 'shell':
        await openProjectShell(context, conn, project);
      case 'files':
        await showPanel<void>(
          context,
          FilesScreen(conn: conn, root: project.path, title: project.name),
          width: 760,
          height: 640,
        );
      case 'history':
        final id = await showPanel<String>(
          context,
          HistoryScreen(conn: conn, project: project),
          width: 680,
          height: 600,
        );
        if (id != null) onOpenSession(id);
      case 'doNotDisturb':
        await editMute(
          context,
          name: project.name,
          until: project.muteUntil,
          set: (minutes) => conn.setMute('project', minutes, id: project.id),
        );
      case 'share':
        await showShareDialog(context, conn, targetId: project.id, project: true, title: project.name);
      case 'worktree':
        await guard(context, () => conn.updateProject(project.id, alwaysWorktree: !project.alwaysWorktree));
      case 'rename':
        final name = await promptText(context, title: '프로젝트 이름 바꾸기', initial: project.name);
        if (name != null && name.isNotEmpty && context.mounted) {
          await guard(context, () => conn.updateProject(project.id, name: name));
        }
      case 'remove':
        final ok = await confirmAction(
          context,
          title: '${project.name}를 목록에서 뺄까요?',
          body:
              '실행 중인 세션은 멈추고, Halyard에서 프로젝트와 세션 목록만 사라집니다. '
              '서버의 폴더와 대화 기록은 그대로 남습니다.',
          confirm: '빼기',
          destructive: true,
        );
        if (ok && context.mounted) await guard(context, () => conn.call('project.remove', {'id': project.id}));
    }
  }

  /// The project's menu, the same from a right-click (at [at]) and from
  /// its "⋯" button (below it).
  Future<void> _showMenu(BuildContext context, Offset? at) async {
    // A guest has the project's sessions and nothing else of it.
    if (conn.isGuest) {
      if (!conn.canCreateIn(project.id)) return;
      final v = await showAppMenu<String>(context, at: at, [menuItem('new', '새 세션…', checked: false)]);
      if (v == 'new') onNew();
      return;
    }
    final plugins = PluginMenu(conn, 'project.contextMenu', {'projectId': project.id});
    final v = await showAppMenu<String>(context, at: at, [
      menuItem('new', '새 세션…', checked: false),
      ...plugins.items,
      menuItem('files', '파일 보기…', checked: false),
      menuItem('shell', '터미널 열기', checked: false),
      if (conn.profile.local && fileManagerName != null) menuItem('reveal', '$fileManagerName에서 열기', checked: false),
      menuItem('copyPath', '경로 복사', checked: false),
      menuItem('history', '지난 세션…', checked: false),
      if (conn.canShare) menuItem('share', '공유…', checked: conn.sharesOf(project.id).isNotEmpty),
      menuItem('doNotDisturb', '방해 금지…', checked: project.doNotDisturb, enabled: conn.connected),
      if (project.git) menuItem('worktree', '새 세션은 항상 workspace로', checked: project.alwaysWorktree),
      menuItem('rename', '이름 바꾸기…', checked: false),
      const PopupMenuDivider(),
      menuItem('remove', '목록에서 빼기', checked: false),
    ]);
    if (v == 'new') {
      onNew();
    } else if (v != null && context.mounted && !plugins.open(context, v)) {
      await _menu(context, v);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final waiting = sessions.where((s) => s.state == SessionState.waiting).length;
    final working = sessions.where((s) => s.state == SessionState.working || s.state == SessionState.starting).length;
    final total = sessions.isEmpty ? null : Pill('${sessions.length}', color: p.muted, bold: false);
    final waitingPill = waiting == 0
        ? null
        : Pill(
            '$waiting',
            color: p.amber,
            icon: Text(
              '!',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: p.amber),
            ),
          );
    final workingPill = working == 0
        ? null
        : Pill('$working', color: p.accent, icon: const StatusIcon(SessionState.working, size: 9));
    return HoverTile(
      chevron: false,
      height: groupRowHeight,
      padding: const EdgeInsets.only(left: rowInset),
      onTap: () => onToggle(!open),
      onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
      child: LayoutBuilder(
        builder: (context, box) {
          // The total stays; what is waiting or working comes beside it. A
          // narrow row keeps only the most urgent, so the buttons stay in it.
          final pills = box.maxWidth >= _allPills
              ? [?total, ?waitingPill, ?workingPill]
              : [?(waitingPill ?? workingPill ?? total)];
          return Row(
            children: [
              FoldChevron(open: open),
              const SizedBox(width: 4),
              Expanded(
                child: Tooltip(
                  message: project.path,
                  waitDuration: rowTooltipWait,
                  child: Text(
                    project.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (project.muteUntil != 0) MuteStatusIcon(until: project.muteUntil),
              for (final pill in pills) ...[pill, const SizedBox(width: 4)],
              IconBtn(
                icon: Icons.add_comment_outlined,
                tooltip: '이 프로젝트에 새 세션',
                size: 14,
                onPressed: conn.connected && conn.canCreateIn(project.id) ? onNew : null,
              ),
              Builder(
                builder: (bc) =>
                    IconBtn(icon: Icons.more_horiz, size: 14, tooltip: '프로젝트 메뉴', onPressed: () => _showMenu(bc, null)),
              ),
            ],
          );
        },
      ),
    );
  }

  /// A row narrower than this (a sidebar under about 250px) shows one pill.
  static const _allPills = 230.0;
}

extension on SessionInfo {
  /// The title, or 제목 없음 for a session that has none yet.
  String get displayTitle => title.isEmpty ? '제목 없음' : title;
}

/// A row that stays at the top of the list while what it heads scrolls by.
class _PinnedRow extends SliverPersistentHeaderDelegate {
  _PinnedRow({required this.height, required this.color, required this.gutter, required this.child});
  final double height;
  final Color color;
  final double gutter;
  final Widget child;

  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => ColoredBox(
    color: color,
    child: Padding(
      padding: EdgeInsets.symmetric(horizontal: gutter),
      child: child,
    ),
  );

  @override
  bool shouldRebuild(_PinnedRow old) => true;
}

/// Opens [path], a folder of the local server's, in the file manager.
Future<void> openInFileManager(BuildContext context, String path) async {
  final ok = await revealFolder(path);
  if (!ok && context.mounted) showToast(context, '폴더를 찾을 수 없습니다: $path');
}

/// Copies [path] and says so.
Future<void> copyPath(BuildContext context, String path) async {
  await Clipboard.setData(ClipboardData(text: path));
  if (context.mounted) showToast(context, '경로를 복사했습니다');
}

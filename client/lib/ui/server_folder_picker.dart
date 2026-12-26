// The same server browser chooses projects and destinations for exported files.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'theme.dart';
import 'widgets.dart';

class ServerFolderPicker extends StatefulWidget {
  const ServerFolderPicker({super.key, required this.conn, required this.onPick, this.tabIndex, this.saveAs});
  final ServerConn conn;
  final int? tabIndex;

  /// With a file name, browse for a destination instead of adding projects.
  final String? saveAs;
  final Future<void> Function(String path, {required bool create}) onPick;

  @override
  State<ServerFolderPicker> createState() => _ServerFolderPickerState();
}

typedef _Location = ({String path, String query, bool git, double offset});

// Use the server's path syntax even on a phone connected to a Windows PC.
String _child(String path, String name) {
  final separator = path.startsWith(r'\\') || RegExp(r'^[A-Za-z]:\\').hasMatch(path) ? '\\' : '/';
  return path.endsWith(separator) ? '$path$name' : '$path$separator$name';
}

class _ServerFolderPickerState extends State<ServerFolderPicker> with AutomaticKeepAliveClientMixin {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _path = TextEditingController();
  final _pathFocus = FocusNode();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _back = <_Location>[];
  final _forward = <_Location>[];
  FsListing? _listing;
  List<FsEntry> _folders = const [];
  List<FsEntry> _matches = const [];
  bool _hidden = false;
  bool _git = false;
  bool _editing = false;
  bool _loading = false;
  bool _picking = false;
  int _request = 0;
  String? _error;
  String? _failedPath;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _go(widget.conn.info?.projectsDir ?? '~', fallback: true);
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    _path.dispose();
    _pathFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter() {
    final query = _search.text.trim().toLowerCase();
    _matches = query.isEmpty && !_git
        ? _folders
        : [
            for (final e in _folders)
              if ((!_git || e.git) && (query.isEmpty || e.name.toLowerCase().contains(query))) e,
          ];
  }

  void _refilter() {
    setState(_filter);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// Only a successful navigation changes history. Returning to a large
  /// directory restores its filter and scroll position.
  Future<void> _go(String path, {bool fallback = false, int step = 0}) async {
    if (_picking) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listing = await widget.conn.listDir(path, hidden: _hidden, dirsOnly: true);
      if (!mounted || request != _request) return;
      final previous = _listing;
      final changed = previous?.path != listing.path;
      if (changed && previous != null) {
        final here = (
          path: previous.path,
          query: _search.text,
          git: _git,
          offset: _scroll.hasClients ? _scroll.offset : 0.0,
        );
        final stack = step < 0 ? _forward : _back;
        stack.add(here);
        if (stack.length > 64) stack.removeAt(0);
        if (step == 0) _forward.clear();
        final target = step == 0 ? null : (step < 0 ? _back : _forward).removeLast();
        _search.text = target?.query ?? '';
        _git = target?.git ?? false;
        _searchFocus.unfocus();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && request == _request && _scroll.hasClients) {
            _scroll.jumpTo((target?.offset ?? 0).clamp(0.0, _scroll.position.maxScrollExtent).toDouble());
          }
        });
      }
      setState(() {
        _loading = false;
        _editing = false;
        _listing = listing;
        // Older servers ignore dirsOnly.
        _folders = listing.entries.where((e) => e.dir).toList();
        _filter();
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      if (fallback && path != '~') return _go('~');
      setState(() {
        _loading = false;
        _failedPath = path;
        _error = e.toString();
      });
    }
  }

  void _up() {
    if (_listing?.parent case final parent?) {
      _go(parent, step: _back.lastOrNull?.path == parent ? -1 : 0);
    }
  }

  void _edit() {
    if ((_loading && _listing == null) || _picking) return;
    _path.text = _listing?.path ?? _failedPath ?? '';
    _path.selection = TextSelection(baseOffset: 0, extentOffset: _path.text.length);
    setState(() => _editing = true);
    _pathFocus.requestFocus();
  }

  void _cancelEdit() {
    setState(() {
      _request++;
      _loading = false;
      _editing = false;
      if (_listing != null) _error = null;
    });
  }

  void _submitPath() {
    final path = _path.text.trim();
    if (path.isEmpty) return _cancelEdit();
    final base = _listing?.path;
    final absolute =
        path.startsWith('/') ||
        path.startsWith('~') ||
        path.startsWith(r'\\') ||
        RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(path);
    _go(absolute || base == null ? path : _child(base, path));
  }

  void _find() {
    if (_editing) _cancelEdit();
    _searchFocus.requestFocus();
    _search.selection = TextSelection(baseOffset: 0, extentOffset: _search.text.length);
  }

  void _clear() {
    _search.clear();
    _refilter();
  }

  Future<void> _pick(String path, {bool create = false}) async {
    if (_loading || _picking || _editing) return;
    setState(() {
      _error = null;
      _picking = true;
    });
    try {
      await widget.onPick(path, create: create);
    } catch (error) {
      if (!mounted) return;
      _error = widget.saveAs != null && error is RpcException && error.code == 'conflict'
          ? '같은 이름의 파일이 있습니다. 다른 폴더를 선택하세요.'
          : error.toString();
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _newFolder() async {
    final base = _listing!.path;
    final name = await promptText(context, title: '새 프로젝트 폴더', label: '폴더 이름', hint: 'my-app', confirm: '만들기');
    if (!mounted || name == null) return;
    if (name.isEmpty || name == '.' || name == '..' || name.contains(RegExp(r'[/\\]'))) {
      showToast(context, '경로 구분자 없이 폴더 이름을 입력하세요.');
      return;
    }
    await _pick(_child(base, name), create: true);
  }

  void _bookmark(String path) {
    final bookmarks = widget.conn.profile.folderBookmarks;
    setState(() {
      if (!bookmarks.remove(path)) bookmarks.add(path);
    });
    guard(context, widget.conn.onProfileChanged);
  }

  Widget _places(ValueChanged<String> go, {StateSetter? update}) {
    final p = Palette.of(context);
    final conn = widget.conn;
    final bookmarks = conn.profile.folderBookmarks;
    final projects = conn.projects;
    String bookmarkName(String path) {
      final name = path.split(RegExp(r'[/\\]')).last;
      return name.isEmpty ? path : name;
    }

    Widget place(IconData icon, String name, String path, {bool saved = false}) => HoverTile(
      tooltip: path,
      onTap: () => go(path),
      selected: _listing?.path == path,
      chevron: false,
      height: isDesktop ? 32 : 46,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          Icon(icon, size: 16, color: saved ? p.amber : p.muted),
          const SizedBox(width: 8),
          Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (saved)
            IconBtn(
              icon: Icons.close,
              size: 14,
              tooltip: '즐겨찾기에서 삭제',
              onPressed: () {
                _bookmark(path);
                update?.call(() {});
              },
            ),
        ],
      ),
    );
    Widget label(String title) => Padding(padding: const EdgeInsets.fromLTRB(8, 12, 8, 4), child: SectionLabel(title));
    return CustomScrollView(
      primary: false,
      slivers: [
        SliverList.list(
          children: [
            place(Icons.home_outlined, '홈', conn.info?.home.isNotEmpty == true ? conn.info!.home : '~'),
            if (conn.info?.projectsDir case final dir? when dir.isNotEmpty)
              place(Icons.folder_special_outlined, '프로젝트 폴더', dir),
            if (bookmarks.isNotEmpty) label('즐겨찾기'),
            for (final path in bookmarks) place(Icons.star_rounded, bookmarkName(path), path, saved: true),
            if (projects.isNotEmpty) label('등록된 프로젝트'),
          ],
        ),
        SliverList.builder(
          itemCount: projects.length,
          itemBuilder: (context, i) => place(Icons.folder_outlined, projects[i].name, projects[i].path),
        ),
      ],
    );
  }

  Future<void> _showPlaces() async {
    final result = await showAppDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('바로가기'),
        contentPadding: const EdgeInsets.all(12),
        content: SizedBox(
          width: 320,
          height: 320,
          child: StatefulBuilder(
            builder: (context, update) => _places((path) => Navigator.pop(context, path), update: update),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기'))],
      ),
    );
    if (mounted && result != null) _go(result);
  }

  Widget _pathBar(bool wide) {
    final p = Palette.of(context);
    final l = _listing;
    final saved = widget.conn.profile.folderBookmarks.contains(l?.path);
    if (_editing) {
      return Row(
        children: [
          Expanded(
            child: TextField(
              focusNode: _pathFocus,
              controller: _path,
              autocorrect: false,
              style: mono(context),
              decoration: const InputDecoration(hintText: '경로 입력 · ~/Pjs 또는 하위 폴더'),
              onSubmitted: (_) => _submitPath(),
            ),
          ),
          IconBtn(icon: Icons.arrow_forward, tooltip: '이동', onPressed: _submitPath),
          IconBtn(icon: Icons.close, tooltip: '경로 입력 취소', onPressed: _cancelEdit),
        ],
      );
    }
    return Row(
      children: [
        if (!wide) IconBtn(icon: Icons.bookmarks_outlined, tooltip: '바로가기', onPressed: _showPlaces),
        IconBtn(
          icon: Icons.arrow_back,
          tooltip: '뒤로',
          onPressed: _back.isEmpty ? null : () => _go(_back.last.path, step: -1),
        ),
        if (wide || _forward.isNotEmpty)
          IconBtn(
            icon: Icons.arrow_forward,
            tooltip: '앞으로',
            onPressed: _forward.isEmpty ? null : () => _go(_forward.last.path, step: 1),
          ),
        IconBtn(icon: Icons.arrow_upward, tooltip: '상위 폴더', onPressed: l?.parent == null ? null : _up),
        const SizedBox(width: 4),
        Expanded(
          child: Tooltip(
            message: '${l?.path ?? ''}\n경로 입력 (${modKey}L)',
            child: InkWell(
              borderRadius: rowRadius,
              onTap: _edit,
              child: Container(
                height: controlHeight,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  borderRadius: rowRadius,
                  border: Border.all(color: p.border),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: SingleChildScrollView(
                          key: ValueKey(l?.path),
                          scrollDirection: Axis.horizontal,
                          reverse: true,
                          child: Text(l?.path ?? '경로 입력', style: mono(context), maxLines: 1, softWrap: false),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(Icons.edit_outlined, size: 14, color: p.muted),
                  ],
                ),
              ),
            ),
          ),
        ),
        IconBtn(
          icon: saved ? Icons.star_rounded : Icons.star_outline_rounded,
          tooltip: saved ? '즐겨찾기 해제' : '즐겨찾기에 추가',
          color: saved ? p.amber : p.muted,
          size: 19,
          onPressed: l == null ? null : () => _bookmark(l.path),
        ),
      ],
    );
  }

  Widget _filters() {
    final p = Palette.of(context);
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _search,
            focusNode: _searchFocus,
            autocorrect: false,
            textInputAction: TextInputAction.search,
            onChanged: (_) => _refilter(),
            onSubmitted: (_) {
              if (_matches.length == 1) {
                _go(_child(_listing!.path, _matches.single.name));
              }
            },
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search, size: 17),
              hintText: '폴더 검색',
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconBtn(icon: Icons.close, tooltip: '검색 지우기', onPressed: _clear),
            ),
          ),
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: _git ? '모든 폴더 보기' : 'Git 저장소만 보기',
          child: Semantics(
            toggled: _git,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: _git ? p.accent : p.muted,
                backgroundColor: _git ? p.accentSoft : null,
                minimumSize: Size.square(controlHeight),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () {
                _git = !_git;
                _refilter();
              },
              child: const Text('Git'),
            ),
          ),
        ),
        IconBtn(
          icon: _hidden ? Icons.visibility : Icons.visibility_off_outlined,
          tooltip: _hidden ? '숨김 폴더 감추기' : '숨김 폴더 보기',
          color: _hidden ? p.accent : p.muted,
          onPressed: () {
            _hidden = !_hidden;
            _go(_listing?.path ?? _failedPath ?? '~');
          },
        ),
        IconBtn(icon: Icons.refresh, tooltip: '새로 고침', onPressed: () => _go(_listing?.path ?? _failedPath ?? '~')),
      ],
    );
  }

  Widget _list() {
    final p = Palette.of(context);
    final l = _listing;
    if (l == null) {
      return Center(
        child: _loading
            ? const Spinner(size: 20)
            : TextButton(onPressed: () => _go(_failedPath ?? '~'), child: const Text('다시 시도')),
      );
    }
    if (_matches.isEmpty) {
      final text = _search.text.isNotEmpty
          ? '검색 결과가 없습니다'
          : _git
          ? 'Git 저장소가 없습니다'
          : '하위 폴더가 없습니다';
      return Center(
        child: Text(text, style: TextStyle(color: p.muted)),
      );
    }
    return ListView.builder(
      controller: _scroll,
      itemCount: _matches.length,
      itemExtent: isDesktop ? 38 : 52,
      itemBuilder: (context, i) {
        final e = _matches[i];
        final path = _child(l.path, e.name);
        return ListTile(
          dense: true,
          minLeadingWidth: 18,
          horizontalTitleGap: 10,
          contentPadding: const EdgeInsets.symmetric(horizontal: 10),
          leading: Icon(e.git ? Icons.source_outlined : Icons.folder_outlined, size: 18, color: p.accent),
          title: Tooltip(
            message: e.name,
            waitDuration: rowTooltipWait,
            child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          onTap: () => _go(path),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (e.git) Pill('Git', color: p.muted, background: p.panel2, bold: false),
              if (widget.saveAs == null)
                TextButton(onPressed: _loading || _editing ? null : () => _pick(path), child: const Text('추가'))
              else
                Icon(Icons.chevron_right, color: p.muted, size: 18),
            ],
          ),
        );
      },
    );
  }

  Widget _browser(bool wide) {
    final p = Palette.of(context);
    final l = _listing;
    final ready = l != null && !_loading && !_picking && !_editing;
    final file = widget.saveAs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _pathBar(wide),
        if (!_editing) ...[const SizedBox(height: 6), _filters()],
        if (_error case final message?)
          Tooltip(
            message: message,
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: p.red),
            ),
          ),
        const SizedBox(height: 6),
        if (_loading && l != null) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: Material(
            clipBehavior: Clip.antiAlias,
            color: p.bg,
            shape: RoundedRectangleBorder(
              borderRadius: rowRadius,
              side: BorderSide(color: p.border),
            ),
            child: _list(),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            if (file == null)
              OutlinedButton.icon(
                onPressed: ready ? _newFolder : null,
                icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                label: const Text('새 폴더'),
              ),
            const SizedBox(width: 6),
            Expanded(
              child: Tooltip(
                message: file ?? '${_matches.length}개 폴더',
                child: Text(
                  file ?? '${_matches.length}개',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              ),
            ),
            const SizedBox(width: 6),
            FilledButton(
              onPressed: ready ? () => _pick(file == null ? l.path : _child(l.path, file)) : null,
              child: _picking ? const Spinner() : Text(file == null ? '이 폴더 추가' : '여기에 저장'),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final p = Palette.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 650;
    final body = CallbackShortcuts(
      bindings: {
        for (final mac in [false, true]) ...{
          SingleActivator(LogicalKeyboardKey.keyF, control: !mac, meta: mac): _find,
          SingleActivator(LogicalKeyboardKey.keyL, control: !mac, meta: mac): _edit,
        },
        if (_back.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): () => _go(_back.last.path, step: -1),
        if (_forward.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () => _go(_forward.last.path, step: 1),
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): _up,
        if (_editing || _search.text.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.escape): _editing ? _cancelEdit : _clear,
      },
      child: Focus(
        autofocus: true,
        child: AbsorbPointer(
          absorbing: _picking,
          child: Padding(
            padding: EdgeInsets.fromLTRB(wide ? 16 : 12, 8, wide ? 16 : 12, 8),
            child: Row(
              children: [
                if (wide) ...[
                  SizedBox(width: 168, child: _places((path) => _go(path))),
                  VerticalDivider(width: 24, color: p.border),
                ],
                Expanded(child: _browser(wide)),
              ],
            ),
          ),
        ),
      ),
    );
    if (isDesktop) return body;
    // Project tabs have a minimum height. A standalone destination picker
    // also needs room to scroll when the landscape keyboard covers the page.
    final panel = widget.tabIndex != null
        ? body
        : LayoutBuilder(
            builder: (context, box) => SingleChildScrollView(
              primary: false,
              child: SizedBox(height: box.maxHeight.clamp(230.0, double.infinity), child: body),
            ),
          );
    final tabs = DefaultTabController.maybeOf(context);
    Widget withBack(Widget child) {
      final active = widget.tabIndex == null || tabs?.index == widget.tabIndex;
      return PopScope(
        canPop: !active || (!_editing && _search.text.isEmpty && _back.isEmpty),
        onPopInvokedWithResult: (popped, _) {
          if (popped || !active) return;
          if (_editing) {
            _cancelEdit();
          } else if (_search.text.isNotEmpty) {
            _clear();
          } else if (_back.isNotEmpty) {
            _go(_back.last.path, step: -1);
          }
        },
        child: child,
      );
    }

    if (tabs == null) return withBack(panel);
    return ListenableBuilder(listenable: tabs, builder: (_, child) => withBack(child!), child: panel);
  }
}

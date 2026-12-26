// Adding a project: clone a GitHub repository with the server's gh login,
// pick a folder on the server, or clone any git URL.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'plugin_view.dart';
import 'server_folder_picker.dart';
import 'theme.dart';
import 'widgets.dart';

class AddedProject {
  AddedProject(this.project, this.startSession);
  final Project project;
  final bool startSession;
}

Future<AddedProject?> showAddProjectDialog(BuildContext context, ServerConn conn) {
  return showAppDialog<AddedProject>(
    context: context,
    builder: (_) => _AddProjectDialog(conn: conn),
  );
}

class _AddProjectDialog extends StatefulWidget {
  const _AddProjectDialog({required this.conn});
  final ServerConn conn;

  @override
  State<_AddProjectDialog> createState() => _AddProjectDialogState();
}

class _AddProjectDialogState extends State<_AddProjectDialog> {
  bool _startSession = true;

  void _done(Project p) => Navigator.pop(context, AddedProject(p, _startSession));

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final size = MediaQuery.sizeOf(context);
    // A phone's keyboard takes the bottom of the screen: the dialog fits
    // in what is left (it was cut off below), with less margin around it.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final phone = size.width < 600 || size.height < 440 || (!isDesktop && size.shortestSide < 600);
    final inset = phone ? 8.0 : 16.0;
    final header = Padding(
      padding: EdgeInsets.fromLTRB(phone ? 14 : 20, phone ? 8 : 14, phone ? 6 : 10, 0),
      child: Row(
        children: [
          Expanded(child: Text('프로젝트 추가', style: Theme.of(context).dialogTheme.titleTextStyle)),
          IconBtn(icon: Icons.close, tooltip: '닫기', onPressed: () => Navigator.pop(context)),
        ],
      ),
    );
    final replacements = PluginView.at(widget.conn, 'project.create.folder').toList();
    final extras = [...replacements.skip(1), ...PluginView.at(widget.conn, 'project.create.tabs')];
    Widget panel(PluginView view) => PluginPanel(
      key: ObjectKey(view.children.first),
      view: view,
      conn: widget.conn,
      onDone: _done,
    );
    final tabs = TabBar(
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelColor: p.text,
      unselectedLabelColor: p.muted,
      indicatorColor: p.accent,
      dividerColor: p.border,
      padding: EdgeInsets.symmetric(horizontal: phone ? 2 : 8),
      tabs: [
        const Tab(text: 'GitHub'),
        Tab(text: replacements.firstOrNull?.title ?? '서버 폴더'),
        const Tab(text: 'Git URL'),
        for (final view in extras) Tab(text: view.title),
        if (replacements.isNotEmpty) const Tab(text: '서버 폴더 (기본)'),
      ],
    );
    final folders = ServerFolderPicker(
      conn: widget.conn,
      tabIndex: replacements.isEmpty ? 1 : tabs.tabs.length - 1,
      onPick: (path, {required create}) async {
        final project = await widget.conn.addProject(path, create: create);
        if (context.mounted && ModalRoute.isCurrentOf(context) == true) _done(project);
      },
    );
    final views = TabBarView(
      children: [
        _GitHubTab(conn: widget.conn, onDone: _done, keyboard: phone && keyboard > 0),
        if (replacements.isEmpty) folders else panel(replacements.first),
        _UrlTab(conn: widget.conn, onDone: _done),
        for (final view in extras) panel(view),
        if (replacements.isNotEmpty) folders,
      ],
    );
    final footer = Container(
      padding: EdgeInsets.fromLTRB(phone ? 6 : 12, phone ? 2 : 4, phone ? 14 : 20, phone ? 4 : 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: CheckboxListTile(
        value: _startSession,
        onChanged: (v) => setState(() => _startSession = v ?? false),
        dense: true,
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('추가한 뒤 바로 새 세션 시작'),
      ),
    );
    return Dialog(
      insetPadding: EdgeInsets.all(inset),
      child: SizedBox(
        width: 720,
        height: (size.height - keyboard - inset * 2 - MediaQuery.paddingOf(context).vertical).clamp(240.0, 640.0),
        child: DefaultTabController(
          length: tabs.tabs.length,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: phone
                ? [
                    // On a phone the title, the tabs and the tab's page
                    // scroll as one when the keyboard leaves too little
                    // room; the page keeps enough height for its list.
                    Expanded(
                      child: CustomScrollView(
                        slivers: [
                          SliverToBoxAdapter(child: header),
                          SliverToBoxAdapter(child: tabs),
                          SliverLayoutBuilder(
                            builder: (context, c) {
                              final tab = DefaultTabController.of(context);
                              return ListenableBuilder(
                                listenable: tab,
                                builder: (context, child) => SliverToBoxAdapter(
                                  child: SizedBox(
                                    height: math.max(
                                      tab.index < _phonePage.length ? _phonePage[tab.index] : 230.0,
                                      c.viewportMainAxisExtent - c.precedingScrollExtent,
                                    ),
                                    child: child,
                                  ),
                                ),
                                child: views,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                    footer,
                  ]
                : [header, tabs, Expanded(child: views), footer],
          ),
        ),
      ),
    );
  }

  /// The least height each tab's page gets on a phone, by tab: the rows
  /// around its list (the GitHub tab's login row goes while the keyboard
  /// is up) and two repositories or a few folders; the URL tab scrolls.
  static const _phonePage = [280.0, 230.0, 200.0];
}

class _GitHubTab extends StatefulWidget {
  const _GitHubTab({required this.conn, required this.onDone, this.keyboard = false});
  final ServerConn conn;
  final void Function(Project) onDone;

  /// A phone's keyboard is up. Read above the dialog: a [Dialog] hides the
  /// keyboard's inset from what it holds.
  final bool keyboard;

  @override
  State<_GitHubTab> createState() => _GitHubTabState();
}

class _GitHubTabState extends State<_GitHubTab> with AutomaticKeepAliveClientMixin {
  GitHubStatus? _status;
  List<GitHubOwner> _owners = const [];
  GitHubOwner? _owner;
  List<GitHubRepo>? _repos;
  bool _more = false;
  bool _loadingMore = false;
  String? _moreError;
  int _page = 0;
  int _asked = 0; // the latest listing, so slower earlier ones are dropped
  Timer? _searching;
  String? _error;
  final _query = TextEditingController();
  final _name = TextEditingController();
  GitHubRepo? _picked;
  bool _busy = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searching?.cancel();
    _query.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _repos = null;
    });
    try {
      final st = await widget.conn.githubStatus();
      if (!mounted) return;
      setState(() => _status = st);
      if (!st.loggedIn) return;
      final owners = await widget.conn.githubOwners();
      if (!mounted) return;
      setState(() {
        _owners = owners;
        _owner = owners.contains(_owner) ? _owner : owners.firstOrNull;
      });
      await _list();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  /// Lists the chosen owner from its first page.
  Future<void> _list() async {
    final owner = _owner;
    if (owner == null) return;
    final asked = ++_asked;
    setState(() {
      _repos = null;
      _more = false;
      _loadingMore = false;
      _moreError = null;
      _page = 0;
      _error = null;
    });
    try {
      final (repos, more) = await widget.conn.githubRepos(owner, query: _query.text.trim());
      if (!mounted || asked != _asked) return;
      setState(() {
        _repos = repos;
        _more = more;
        _page = 1;
      });
    } catch (e) {
      if (mounted && asked == _asked) setState(() => _error = e.toString());
    }
  }

  /// The next page, when the end of the list comes into view.
  Future<void> _loadMore() async {
    final owner = _owner;
    if (owner == null || _loadingMore || !_more || _moreError != null) return;
    final asked = _asked;
    setState(() => _loadingMore = true);
    try {
      final (repos, more) = await widget.conn.githubRepos(owner, query: _query.text.trim(), page: _page + 1);
      if (!mounted || asked != _asked) return;
      setState(() {
        _repos = [..._repos!, ...repos];
        _more = more;
        _page++;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || asked != _asked) return;
      setState(() {
        _moreError = e.toString();
        _loadingMore = false;
      });
    }
  }

  void _search(String _) {
    _searching?.cancel();
    _searching = Timer(const Duration(milliseconds: 400), _list);
    setState(() {});
  }

  /// The row past the end: building it means the end came into view.
  Widget _moreRow(BuildContext context) {
    if (_moreError != null) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: Center(
          child: TextButton(
            onPressed: () {
              setState(() => _moreError = null);
              unawaited(_loadMore());
            },
            child: const Text('더 불러오지 못했습니다. 다시 시도'),
          ),
        ),
      );
    }
    if (!_loadingMore) WidgetsBinding.instance.addPostFrameCallback((_) => _loadMore());
    return const Padding(
      padding: EdgeInsets.all(12),
      child: Center(child: SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))),
    );
  }

  Future<void> _clone() async {
    final r = _picked;
    if (r == null) return;
    setState(() => _busy = true);
    final proj = await guard(context, () => widget.conn.cloneProject(repo: r.fullName, name: _name.text.trim()));
    if (!mounted) return;
    setState(() => _busy = false);
    if (proj != null) widget.onDone(proj);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final p = Palette.of(context);
    final st = _status;
    if (_error != null) {
      return EmptyState(
        icon: Icons.error_outline,
        title: 'GitHub 정보를 가져오지 못했습니다',
        body: _error,
        action: OutlinedButton(onPressed: _load, child: const Text('다시 시도')),
      );
    }
    if (st == null) return const Center(child: CircularProgressIndicator());
    if (!st.loggedIn) {
      return EmptyState(
        icon: Icons.key_off_outlined,
        title: '서버의 gh가 로그인되어 있지 않습니다',
        body: '서버에서 gh auth login을 실행한 뒤 다시 시도하세요.\n${st.error ?? ''}',
        action: OutlinedButton(onPressed: _load, child: const Text('다시 확인')),
      );
    }
    final repos = _repos ?? const <GitHubRepo>[];
    final dest =
        '${widget.conn.info?.projectsDir ?? '~/projects'}/${_name.text.isEmpty ? (_picked?.name ?? '…') : _name.text}';
    final phone = isPhoneWidth(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(phone ? 12 : 20, phone ? 8 : 12, phone ? 12 : 20, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // With a phone's keyboard up the list needs the room more than
          // who is logged in.
          if (!widget.keyboard) ...[
            Row(
              children: [
                CircleAvatar(
                  radius: 13,
                  backgroundColor: p.accentSoft,
                  child: Text(
                    st.login!.substring(0, 1).toUpperCase(),
                    style: TextStyle(fontSize: 12, color: p.accent, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '서버의 gh 로그인 사용 · ${st.login}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                      Text(
                        '앱은 토큰을 따로 받지 않습니다',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.muted),
                      ),
                    ],
                  ),
                ),
                TextButton(onPressed: _load, child: const Text('새로 고침')),
              ],
            ),
            const SizedBox(height: 10),
          ],
          Row(
            children: [
              Container(
                height: controlHeight,
                padding: const EdgeInsets.only(left: 12, right: 6),
                constraints: const BoxConstraints(maxWidth: 220),
                decoration: BoxDecoration(
                  border: Border.all(color: p.border),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<GitHubOwner>(
                    value: _owner,
                    isDense: true,
                    isExpanded: false,
                    borderRadius: BorderRadius.circular(8),
                    items: [
                      for (final o in _owners)
                        DropdownMenuItem(
                          value: o,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 170),
                            child: Text(o.label, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                    ],
                    onChanged: (o) {
                      if (o == null || o == _owner) return;
                      _searching?.cancel();
                      setState(() => _owner = o);
                      unawaited(_list());
                    },
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _query,
                  // On a phone the keyboard would take half the dialog
                  // before anything is typed.
                  autofocus: isDesktop,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search, size: 16),
                    hintText: _owner == null ? '저장소 검색' : '${_owner!.label}에서 검색',
                  ),
                  onChanged: _search,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: Container(
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(10)),
              // The border over the clipped content, or the content's corners
              // cut into its curve.
              foregroundDecoration: BoxDecoration(
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(10),
              ),
              clipBehavior: Clip.antiAlias,
              child: _repos == null
                  ? const Center(child: CircularProgressIndicator())
                  : repos.isEmpty
                  ? EmptyState(icon: Icons.search_off, title: _query.text.trim().isEmpty ? '저장소가 없습니다' : '찾는 저장소가 없습니다')
                  : ListView.separated(
                      key: ValueKey(_asked), // a new listing starts at the top
                      itemCount: repos.length + (_more ? 1 : 0),
                      separatorBuilder: (_, _) => const Divider(),
                      itemBuilder: (context, i) {
                        if (i == repos.length) return _moreRow(context);
                        final r = repos[i];
                        final added = r.projectId != null;
                        final picked = _picked?.fullName == r.fullName;
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: HoverTile(
                            chevron: false,
                            selected: picked,
                            onTap: added
                                ? null
                                : () => setState(() {
                                    _picked = r;
                                    _name.text = r.name;
                                  }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                              child: Row(
                                children: [
                                  Icon(Icons.book_outlined, size: 15, color: p.muted),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text.rich(
                                                TextSpan(
                                                  children: [
                                                    TextSpan(
                                                      text: '${r.owner}/',
                                                      style: TextStyle(color: p.muted),
                                                    ),
                                                    TextSpan(
                                                      text: r.name,
                                                      style: const TextStyle(fontWeight: FontWeight.w600),
                                                    ),
                                                  ],
                                                ),
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            if (r.private) ...[
                                              const SizedBox(width: 6),
                                              Pill('비공개', color: p.muted, background: p.panel2, bold: false),
                                            ],
                                          ],
                                        ),
                                        Text(
                                          [
                                            ?r.language,
                                            if (r.updatedAt != null) '${ago(r.updatedAt)} 업데이트',
                                            ?r.description,
                                          ].where((s) => s.isNotEmpty).join(' · '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 12, color: p.muted),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (added) Pill('이미 추가됨', color: p.green, bold: false),
                                  if (picked) Icon(Icons.check_circle, size: 18, color: p.accent),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            // Line the button up with the field, not with its helper text.
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _name,
                  enabled: _picked != null,
                  style: mono(context, size: 12.5),
                  decoration: InputDecoration(
                    labelText: '폴더 이름',
                    helperText: dest.replaceFirst(widget.conn.info?.home ?? '\u0000', '~'),
                    // A long projects folder wraps, so the folder name at
                    // its end, the part being edited, still shows.
                    helperMaxLines: 3,
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _picked == null || _busy ? null : _clone(),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: _picked == null || _busy ? null : _clone,
                child: _busy
                    ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('clone하고 추가'),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

class _UrlTab extends StatefulWidget {
  const _UrlTab({required this.conn, required this.onDone});
  final ServerConn conn;
  final void Function(Project) onDone;

  @override
  State<_UrlTab> createState() => _UrlTabState();
}

class _UrlTabState extends State<_UrlTab> {
  final _url = TextEditingController();
  final _name = TextEditingController();
  bool _busy = false;

  Future<void> _cloneUrl() async {
    setState(() => _busy = true);
    final proj = await guard(context, () => widget.conn.cloneProject(url: _url.text.trim(), name: _name.text.trim()));
    if (!mounted) return;
    setState(() => _busy = false);
    if (proj != null) widget.onDone(proj);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final phone = isPhoneWidth(context);
    return ListView(
      padding: EdgeInsets.fromLTRB(phone ? 12 : 20, phone ? 12 : 16, phone ? 12 : 20, 8),
      children: [
        TextField(
          controller: _url,
          decoration: const InputDecoration(labelText: '저장소 URL', hintText: 'https://… 또는 git@…'),
          // Enter clones, as the button does.
          onSubmitted: (_) => _busy ? null : _cloneUrl(),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _name,
          onSubmitted: (_) => _busy ? null : _cloneUrl(),
          decoration: InputDecoration(
            labelText: '폴더 이름 (선택)',
            helperText: '${widget.conn.info?.projectsDir ?? '~/projects'} 아래에 clone합니다',
            helperMaxLines: 3,
          ),
        ),
        const SizedBox(height: 8),
        Text('서버의 git 인증(SSH 키, credential helper)으로 clone합니다.', style: TextStyle(fontSize: 12, color: p.muted)),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(
            onPressed: _busy ? null : _cloneUrl,
            child: _busy
                ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('clone하고 추가'),
          ),
        ),
      ],
    );
  }
}

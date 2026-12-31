import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'widgets.dart';
import 'desktop_chrome.dart';

typedef _Json = Map<String, dynamic>;

String _str(Object? value) => value is String ? value.trim() : '';

Iterable<_Json> _nodes(Object? list) => list is List ? list.whereType<_Json>() : const [];

class PluginView {
  const PluginView(this.plugin, this.digest, this.title, this.children);
  final String digest;
  final String plugin;
  final String title;
  final List<Map<String, dynamic>> children;

  static Iterable<PluginView> at(ServerConn conn, String target) sync* {
    if (conn.isGuest) return;
    for (final plugin in conn.enabledPlugins) {
      final id = _str(plugin['id']);
      if (id.isEmpty) continue;
      for (final view in _nodes(plugin['views'])) {
        if (view['target'] != target) continue;
        final children = _nodes(view['children']).toList();
        final title = _str(view['title']);
        if (children.isNotEmpty) {
          yield PluginView(id, _str(plugin['digest']), title.isEmpty ? id : title, children);
        }
      }
    }
  }

  Widget sidebarTile(BuildContext context, ServerConn conn) => ListTile(
    dense: true,
    leading: const Icon(Icons.extension_outlined, size: 18),
    title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
    onTap: () => open(context, conn),
  );

  void open(BuildContext context, ServerConn conn, {Map<String, String> scope = const {}}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => Scaffold(
          appBar: belowTitleBar(AppBar(title: Text(title))),
          body: SafeArea(
            child: PluginPanel(view: this, conn: conn, scope: scope),
          ),
        ),
      ),
    );
  }
}

class PluginMenu {
  PluginMenu(this.conn, String target, this.scope) : views = PluginView.at(conn, target).toList();
  final ServerConn conn;
  final Map<String, String> scope;
  final List<PluginView> views;
  Iterable<PopupMenuItem<String>> get items sync* {
    for (final (index, view) in views.indexed) {
      yield menuItem('plugin:$index', '${view.title} · ${view.plugin}');
    }
  }

  bool open(BuildContext context, String picked) {
    if (!picked.startsWith('plugin:')) return false;
    views[int.parse(picked.substring(7))].open(context, conn, scope: scope);
    return true;
  }
}

/// Only the host constructs widgets and dispatches actions. A view has one
/// form and a replaceable result section, so a response can offer more actions.
class PluginPanel extends StatefulWidget {
  const PluginPanel({super.key, required this.view, required this.conn, this.onDone, this.scope = const {}});
  final Map<String, String> scope;
  final PluginView view;
  final ServerConn conn;
  final ValueChanged<Project>? onDone;

  @override
  State<PluginPanel> createState() => _PluginPanelState();
}

class _PluginPanelState extends State<PluginPanel> {
  final _form = <String, dynamic>{};
  List<_Json> _result = [];
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    await guard(context, action);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _call(String action) => _run(() async {
    final response = await widget.conn.pluginCall(widget.view.plugin, action, {..._form, ...widget.scope});
    if (mounted) setState(() => _result = _nodes(response['children']).toList());
  });

  Future<void> _add(String path) => _run(() async {
    final project = await widget.conn.addProject(path);
    if (!mounted) return;
    if (widget.onDone != null) {
      widget.onDone!(project);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${project.name} 추가됨')));
    }
  });

  Widget _row(_Json node) {
    final title = _str(node['title']);
    final key = _str(node['key']);
    final path = _str(node['path']);
    final action = _str(node['action']);
    switch (node['type']) {
      case 'text':
        return SelectableText(_str(node['text']));
      case 'divider':
        return const Divider();
      case 'input' when key.isNotEmpty:
        return TextFormField(
          key: ValueKey(key),
          initialValue: _form[key],
          decoration: InputDecoration(labelText: _str(node['label'])),
          onChanged: (value) => _form[key] = value,
        );
      case 'button' when action.isNotEmpty:
        return Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonal(
            onPressed: _busy ? null : () => _call(action),
            child: Text(title.isEmpty ? action : title),
          ),
        );
      case 'project' when path.isNotEmpty:
        return ListTile(
          leading: const Icon(Icons.create_new_folder_outlined),
          title: Text(title.isEmpty ? path : title),
          subtitle: title.isEmpty ? null : Text(path),
          onTap: _busy ? null : () => _add(path),
        );
      default:
        return const Text('지원하지 않는 플러그인 항목입니다.');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.conn,
    builder: (context, child) {
      final active = widget.conn.enabledPlugins.any(
        (plugin) => plugin['id'] == widget.view.plugin && plugin['digest'] == widget.view.digest,
      );
      return active ? child! : const Center(child: Text('비활성화된 플러그인입니다.'));
    },
    child: CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: ListTile(
            leading: const Icon(Icons.extension_outlined),
            title: Text(widget.view.title),
            subtitle: Text(widget.view.plugin),
            trailing: _busy ? const CircularProgressIndicator() : null,
          ),
        ),
        for (final node in [...widget.view.children, ..._result])
          if (node['type'] == 'projects' && _str(node['path']).isNotEmpty)
            _Directories(key: ObjectKey(node), conn: widget.conn, path: _str(node['path']), onAdd: _add)
          else
            SliverToBoxAdapter(
              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6), child: _row(node)),
            ),
      ],
    ),
  );
}

class _Directories extends StatefulWidget {
  const _Directories({super.key, required this.conn, required this.path, required this.onAdd});
  final ServerConn conn;
  final String path;
  final ValueChanged<String> onAdd;

  @override
  State<_Directories> createState() => _DirectoriesState();
}

class _DirectoriesState extends State<_Directories> {
  late Future<FsListing> _listing = widget.conn.listDir(widget.path, dirsOnly: true);
  String _query = '';

  @override
  Widget build(BuildContext context) => FutureBuilder<FsListing>(
    future: _listing,
    builder: (context, snapshot) {
      final listing = snapshot.data;
      final dirs = listing?.entries.where((e) => e.dir && e.name.toLowerCase().contains(_query)).toList() ?? [];
      return SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: TextField(
                decoration: InputDecoration(
                  labelText: '${widget.path} 검색',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: IconButton(
                    tooltip: '새로고침',
                    icon: const Icon(Icons.refresh),
                    onPressed: () => setState(() => _listing = widget.conn.listDir(widget.path, dirsOnly: true)),
                  ),
                ),
                onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
              ),
            ),
          ),
          if (snapshot.connectionState == ConnectionState.waiting)
            const SliverToBoxAdapter(child: LinearProgressIndicator())
          else if (dirs.isEmpty)
            SliverToBoxAdapter(child: Center(child: Text(snapshot.error?.toString() ?? '폴더 없음')))
          else
            SliverList.builder(
              itemCount: dirs.length,
              itemBuilder: (context, index) {
                final dir = dirs[index];
                return ListTile(
                  leading: Icon(dir.git ? Icons.source_outlined : Icons.folder_outlined),
                  title: Text(dir.name),
                  trailing: const Icon(Icons.add),
                  onTap: () => widget.onAdd('${listing!.path}/${dir.name}'),
                );
              },
            ),
        ],
      );
    },
  );
}

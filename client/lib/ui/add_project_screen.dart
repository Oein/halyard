import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'widgets.dart';

/// Registers a project: browse the server's folders, create one, or clone
/// a git repository.
class AddProjectScreen extends StatelessWidget {
  const AddProjectScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Add project'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Folder on server'),
              Tab(text: 'Clone repository'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _Browse(conn: conn),
            _Clone(conn: conn),
          ],
        ),
      ),
    );
  }
}

class _Browse extends StatefulWidget {
  const _Browse({required this.conn});
  final ServerConn conn;

  @override
  State<_Browse> createState() => _BrowseState();
}

class _BrowseState extends State<_Browse> {
  FsListing? _listing;
  String? _error;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    _go(widget.conn.info?.projectsDir ?? '~', fallback: '~');
  }

  Future<void> _go(String path, {String? fallback}) async {
    try {
      final l = await widget.conn.listDir(path, hidden: _hidden);
      if (!mounted) return;
      setState(() {
        _listing = l;
        _error = null;
      });
    } catch (e) {
      if (fallback != null) return _go(fallback);
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _add(String path, {bool create = false}) async {
    final p = await guard(context, () => widget.conn.addProject(path, create: create));
    if (p != null && mounted) Navigator.pop(context);
  }

  Future<void> _newFolder() async {
    final l = _listing;
    if (l == null) return;
    final name = await promptText(
      context,
      title: 'New project folder',
      label: 'Folder name',
      hint: 'my-app',
      confirm: 'Create',
    );
    if (name == null || name.isEmpty || name.contains('/')) return;
    await _add('${l.path}/$name', create: true);
  }

  @override
  Widget build(BuildContext context) {
    final l = _listing;
    final t = Theme.of(context);
    return Column(
      children: [
        if (l != null)
          ListTile(
            leading: IconButton(
              tooltip: 'Up',
              icon: const Icon(Icons.arrow_upward),
              onPressed: l.parent == null ? null : () => _go(l.parent!),
            ),
            title: Text(l.path, style: t.textTheme.bodyMedium),
            trailing: IconButton(
              tooltip: _hidden ? 'Hide hidden folders' : 'Show hidden folders',
              icon: Icon(_hidden ? Icons.visibility : Icons.visibility_off_outlined),
              onPressed: () {
                setState(() => _hidden = !_hidden);
                _go(l.path);
              },
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error!, style: TextStyle(color: t.colorScheme.error)),
          ),
        const Divider(),
        Expanded(
          child: l == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  children: [
                    for (final e in l.entries.where((e) => e.dir))
                      ListTile(
                        leading: Icon(e.git ? Icons.source_outlined : Icons.folder_outlined),
                        title: Text(e.name),
                        subtitle: e.git ? const Text('git repository') : null,
                        onTap: () => _go('${l.path == '/' ? '' : l.path}/${e.name}'),
                        trailing: TextButton(onPressed: () => _add('${l.path}/${e.name}'), child: const Text('Add')),
                      ),
                  ],
                ),
        ),
        if (l != null)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: _newFolder,
                    icon: const Icon(Icons.create_new_folder_outlined),
                    label: const Text('New folder'),
                  ),
                  const Spacer(),
                  FilledButton(onPressed: () => _add(l.path), child: const Text('Add this folder')),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _Clone extends StatefulWidget {
  const _Clone({required this.conn});
  final ServerConn conn;

  @override
  State<_Clone> createState() => _CloneState();
}

class _CloneState extends State<_Clone> {
  final _url = TextEditingController();
  final _name = TextEditingController();
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final dir = widget.conn.info?.projectsDir ?? '~/projects';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _url,
          decoration: const InputDecoration(labelText: 'Repository URL', hintText: 'https://github.com/you/app.git'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _name,
          decoration: InputDecoration(labelText: 'Folder name (optional)', helperText: 'Cloned into $dir'),
        ),
        const SizedBox(height: 8),
        Text(
          'The server clones with its own git credentials (SSH keys or a credential helper).',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy
              ? null
              : () async {
                  setState(() => _busy = true);
                  final p = await guard(
                    context,
                    () => widget.conn.cloneProject(_url.text.trim(), name: _name.text.trim()),
                  );
                  if (!mounted) return;
                  setState(() => _busy = false);
                  if (p != null) Navigator.pop(context);
                },
          child: _busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Clone'),
        ),
      ],
    );
  }
}

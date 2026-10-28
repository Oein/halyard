import 'dart:async';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'add_project_screen.dart';
import 'history_screen.dart';
import 'pair_screen.dart';
import 'session_view.dart';
import 'settings_screen.dart';
import 'widgets.dart';

const _wideBreakpoint = 840.0;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _selected;
  StreamSubscription<PermissionRequest>? _alerts;

  @override
  void initState() {
    super.initState();
    _alerts = widget.conn.alerts.listen(_onAlert);
  }

  @override
  void dispose() {
    _alerts?.cancel();
    super.dispose();
  }

  void _onAlert(PermissionRequest r) {
    if (!mounted || r.sessionId == _selected) return;
    final s = widget.conn.sessions[r.sessionId];
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${s?.title ?? 'A session'} needs your answer'),
        action: SnackBarAction(label: 'Open', onPressed: () => _open(r.sessionId)),
      ),
    );
  }

  bool get _wide => MediaQuery.sizeOf(context).width >= _wideBreakpoint;

  void _open(String id) {
    if (_wide) {
      setState(() => _selected = id);
    } else {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SessionScreen(conn: widget.conn, sessionId: id),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.conn,
      builder: (context, _) {
        final sidebar = Sidebar(conn: widget.conn, selected: _wide ? _selected : null, onOpen: _open);
        if (!_wide) {
          return Scaffold(appBar: _appBar(context), body: sidebar);
        }
        final sel = _selected;
        return Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: 320,
                child: Scaffold(appBar: _appBar(context), body: sidebar),
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: sel != null && widget.conn.sessions.containsKey(sel)
                    ? SessionView(key: ValueKey(sel), conn: widget.conn, sessionId: sel, embedded: true)
                    : const EmptyState(
                        icon: Icons.forum_outlined,
                        title: 'Pick a session',
                        body: 'Or start a new one in a project, or a scratch session without one.',
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  PreferredSizeWidget _appBar(BuildContext context) {
    final conn = widget.conn;
    final app = AppScope.of(context);
    return AppBar(
      title: Row(
        children: [
          _LinkDot(conn.status),
          const SizedBox(width: 8),
          Flexible(child: Text(conn.profile.name, overflow: TextOverflow.ellipsis)),
        ],
      ),
      actions: [
        PopupMenuButton<String>(
          tooltip: 'Servers',
          icon: const Icon(Icons.dns_outlined),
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
            const PopupMenuItem(
              value: '+',
              child: ListTile(leading: Icon(Icons.add), title: Text('Add server')),
            ),
          ],
        ),
        IconButton(
          tooltip: 'Settings',
          icon: const Icon(Icons.settings_outlined),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SettingsScreen(conn: conn))),
        ),
      ],
    );
  }
}

class _LinkDot extends StatelessWidget {
  const _LinkDot(this.status);
  final LinkStatus status;

  @override
  Widget build(BuildContext context) {
    final (color, tip) = switch (status) {
      LinkStatus.connected => (Colors.green.shade600, 'Connected'),
      LinkStatus.connecting => (Colors.amber.shade700, 'Connecting…'),
      LinkStatus.offline => (Colors.red.shade400, 'Offline'),
      LinkStatus.rejected => (Colors.red.shade700, 'Not paired'),
    };
    return Tooltip(
      message: tip,
      child: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}

/// Projects, scratch sessions and sessions waiting for an answer.
class Sidebar extends StatelessWidget {
  const Sidebar({super.key, required this.conn, required this.selected, required this.onOpen});
  final ServerConn conn;
  final String? selected;
  final void Function(String id) onOpen;

  Future<void> _newSession(BuildContext context, Project? project) async {
    final opts = await showDialog<_NewSession>(
      context: context,
      builder: (_) => _NewSessionDialog(project: project),
    );
    if (opts == null || !context.mounted) return;
    final s = await guard(
      context,
      () => conn.createSession(
        projectId: project?.id,
        title: opts.title,
        permissionMode: opts.mode,
        model: opts.model,
        prompt: opts.prompt,
      ),
    );
    if (s != null) onOpen(s.id);
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final waiting = conn.waitingSessions;
    final scratch = conn.sessionsOf(null);
    return RefreshIndicator(
      onRefresh: () => guard(context, conn.refresh),
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          if (conn.status != LinkStatus.connected) _StatusBanner(conn: conn),
          if (waiting.isNotEmpty) ...[
            const _Header('Needs you'),
            for (final s in waiting)
              _SessionTile(s: s, selected: s.id == selected, onTap: () => onOpen(s.id), showProject: conn),
          ],
          _Header(
            'Scratch',
            action: IconButton(
              tooltip: 'New scratch session',
              icon: const Icon(Icons.add),
              onPressed: conn.connected ? () => _newSession(context, null) : null,
            ),
          ),
          if (scratch.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Quick sessions in a temporary folder, no project needed.',
                style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
              ),
            ),
          for (final s in scratch) _SessionTile(s: s, selected: s.id == selected, onTap: () => onOpen(s.id)),
          _Header(
            'Projects',
            action: IconButton(
              tooltip: 'Add project',
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: conn.connected
                  ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => AddProjectScreen(conn: conn)))
                  : null,
            ),
          ),
          if (conn.projects.isEmpty && conn.connected)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Add a folder on the server, or clone a repository.',
                style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
              ),
            ),
          for (final p in conn.projects)
            _ProjectTile(
              conn: conn,
              project: p,
              selected: selected,
              onOpen: onOpen,
              onNew: () => _newSession(context, p),
            ),
        ],
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final rejected = conn.status == LinkStatus.rejected;
    final connecting = conn.status == LinkStatus.connecting;
    final fg = connecting ? t.colorScheme.onSurfaceVariant : t.colorScheme.onErrorContainer;
    return Container(
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: connecting ? t.colorScheme.surfaceContainerHigh : t.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(switch (conn.status) {
            LinkStatus.connecting => 'Connecting…',
            LinkStatus.rejected => 'The server refused this device',
            _ => 'Offline',
          }, style: t.textTheme.titleSmall?.copyWith(color: fg)),
          if (conn.error != null) ...[
            const SizedBox(height: 4),
            Text(conn.error!, style: t.textTheme.bodySmall?.copyWith(color: fg)),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              if (!rejected && conn.status != LinkStatus.connecting)
                FilledButton.tonal(onPressed: conn.wake, child: const Text('Retry now')),
              OutlinedButton(
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PairScreen())),
                child: Text(rejected ? 'Pair again' : 'New link'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text, {this.action});
  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 4, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text.toUpperCase(),
              style: t.textTheme.labelSmall?.copyWith(letterSpacing: 1.1, color: t.colorScheme.onSurfaceVariant),
            ),
          ),
          if (action != null) action!,
        ],
      ),
    );
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({required this.s, required this.selected, required this.onTap, this.showProject});
  final SessionInfo s;
  final bool selected;
  final VoidCallback onTap;
  final ServerConn? showProject;

  @override
  Widget build(BuildContext context) {
    final project = s.projectId == null
        ? 'scratch'
        : showProject?.projects.where((p) => p.id == s.projectId).firstOrNull?.name;
    final sub = [
      if (showProject != null && project != null) project,
      relativeTime(s.lastActiveAt),
    ].where((x) => x.isNotEmpty).join(' · ');
    return ListTile(
      selected: selected,
      leading: StateBadge(s.state, compact: true),
      minLeadingWidth: 8,
      title: Text(s.title.isEmpty ? 'Untitled' : s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: sub.isEmpty ? null : Text(sub, maxLines: 1),
      onTap: onTap,
    );
  }
}

class _ProjectTile extends StatelessWidget {
  const _ProjectTile({
    required this.conn,
    required this.project,
    required this.selected,
    required this.onOpen,
    required this.onNew,
  });
  final ServerConn conn;
  final Project project;
  final String? selected;
  final void Function(String) onOpen;
  final VoidCallback onNew;

  Future<void> _menu(BuildContext context, String v) async {
    switch (v) {
      case 'history':
        final id = await Navigator.push<String>(
          context,
          MaterialPageRoute(
            builder: (_) => HistoryScreen(conn: conn, project: project),
          ),
        );
        if (id != null) onOpen(id);
      case 'rename':
        final name = await promptText(context, title: 'Rename project', initial: project.name);
        if (name != null && name.isNotEmpty && context.mounted) {
          await guard(context, () => conn.call('project.rename', {'id': project.id, 'name': name}));
        }
      case 'remove':
        final ok = await confirmAction(
          context,
          title: 'Remove ${project.name}?',
          body:
              'The project and its sessions disappear from remote-cl. Nothing is deleted on the server: '
              'the folder and Claude Code\'s own history stay.',
          confirm: 'Remove',
          destructive: true,
        );
        if (ok && context.mounted) await guard(context, () => conn.call('project.remove', {'id': project.id}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessions = conn.sessionsOf(project.id);
    final t = Theme.of(context);
    return ExpansionTile(
      key: PageStorageKey('project-${project.id}'),
      initiallyExpanded: sessions.any((s) => s.running) || sessions.any((s) => s.id == selected),
      shape: const Border(),
      collapsedShape: const Border(),
      tilePadding: const EdgeInsets.only(left: 12, right: 4),
      leading: Icon(Icons.folder_outlined, color: project.running > 0 ? t.colorScheme.primary : null),
      title: Text(project.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(project.path, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'New session',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: conn.connected ? onNew : null,
          ),
          PopupMenuButton<String>(
            onSelected: (v) => _menu(context, v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'history', child: Text('Past Claude Code sessions…')),
              PopupMenuItem(value: 'rename', child: Text('Rename')),
              PopupMenuItem(value: 'remove', child: Text('Remove from remote-cl')),
            ],
          ),
        ],
      ),
      children: [
        if (sessions.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(56, 0, 16, 12),
            child: Text('No sessions yet', style: t.textTheme.bodySmall),
          ),
        for (final s in sessions)
          Padding(
            padding: const EdgeInsets.only(left: 24),
            child: _SessionTile(s: s, selected: s.id == selected, onTap: () => onOpen(s.id)),
          ),
      ],
    );
  }
}

class _NewSession {
  _NewSession(this.title, this.mode, this.model, this.prompt);
  final String title;
  final String? mode;
  final String model;
  final String prompt;
}

const permissionModes = <String?, String>{
  null: 'Claude Code default',
  'default': 'Ask before each action',
  'acceptEdits': 'Accept edits automatically',
  'plan': 'Plan mode (read only)',
  'auto': 'Auto (Claude decides)',
  'bypassPermissions': 'Bypass all permissions',
};

class _NewSessionDialog extends StatefulWidget {
  const _NewSessionDialog({this.project});
  final Project? project;

  @override
  State<_NewSessionDialog> createState() => _NewSessionDialogState();
}

class _NewSessionDialogState extends State<_NewSessionDialog> {
  final _title = TextEditingController();
  final _model = TextEditingController();
  final _prompt = TextEditingController();
  String? _mode;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.project == null ? 'New scratch session' : 'New session in ${widget.project!.name}'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _prompt,
                autofocus: true,
                minLines: 2,
                maxLines: 6,
                decoration: const InputDecoration(labelText: 'First message (optional)'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _title,
                decoration: const InputDecoration(labelText: 'Title (optional)'),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String?>(
                initialValue: _mode,
                decoration: const InputDecoration(labelText: 'Permissions'),
                items: [for (final e in permissionModes.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) => setState(() => _mode = v),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _model,
                decoration: const InputDecoration(labelText: 'Model (optional)', hintText: 'e.g. opus, sonnet'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () =>
              Navigator.pop(context, _NewSession(_title.text.trim(), _mode, _model.text.trim(), _prompt.text.trim())),
          child: const Text('Start'),
        ),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'pair_screen.dart';
import 'widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Future<List<DeviceInfo>>? _devices;

  @override
  void initState() {
    super.initState();
    if (widget.conn.connected) _devices = widget.conn.devices();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final conn = widget.conn;
    final info = conn.info;
    final t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          const _Section('This server'),
          ListTile(title: const Text('Name'), subtitle: Text(conn.profile.name)),
          ListTile(title: const Text('Address'), subtitle: SelectableText(conn.profile.url)),
          if (info != null) ...[
            ListTile(title: const Text('rcld'), subtitle: Text(info.version)),
            if (info.claudeVersion != null)
              ListTile(title: const Text('Claude Code'), subtitle: Text(info.claudeVersion!)),
            ListTile(title: const Text('Projects folder'), subtitle: Text(info.projectsDir)),
            ListTile(
              title: const Text('Push notifications'),
              subtitle: Text(info.pushEnabled ? 'Enabled on the server' : 'Not configured on the server'),
            ),
          ],
          ListTile(title: const Text('Server id'), subtitle: SelectableText(conn.profile.serverId)),
          const _Section('Devices paired with this server'),
          if (_devices == null)
            const ListTile(title: Text('Connect to see devices'))
          else
            FutureBuilder(
              future: _devices,
              builder: (context, snap) {
                final ds = snap.data;
                if (ds == null) return const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator());
                return Column(
                  children: [
                    for (final d in ds)
                      ListTile(
                        leading: Icon(d.current ? Icons.smartphone : Icons.devices_other),
                        title: Text(d.current ? '${d.name} (this device)' : d.name),
                        subtitle: Text(
                          'Paired ${relativeTime(d.createdAt)} · last seen ${relativeTime(d.lastSeen)}${d.push ? ' · push' : ''}',
                        ),
                        trailing: IconButton(
                          tooltip: 'Revoke',
                          icon: const Icon(Icons.link_off),
                          onPressed: () async {
                            final ok = await confirmAction(
                              context,
                              title: 'Revoke ${d.name}?',
                              body: 'It is disconnected and must be paired again to reconnect.',
                              confirm: 'Revoke',
                              destructive: true,
                            );
                            if (!ok || !context.mounted) return;
                            await guard(context, () => conn.call('device.revoke', {'id': d.id}));
                            if (mounted) setState(() => _devices = d.current ? null : conn.devices());
                          },
                        ),
                      ),
                  ],
                );
              },
            ),
          const _Section('This device'),
          ListTile(
            title: const Text('Device name'),
            subtitle: Text(app.deviceName),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () async {
              final n = await promptText(context, title: 'Device name', initial: app.deviceName);
              if (n == null || n.isEmpty) return;
              await app.setDeviceName(n);
              if (conn.connected && context.mounted)
                await guard(context, () => conn.call('device.rename', {'name': n}));
            },
          ),
          const _Section('Servers'),
          for (final s in app.servers)
            ListTile(
              leading: Icon(s.serverId == conn.profile.serverId ? Icons.radio_button_checked : Icons.radio_button_off),
              title: Text(s.name),
              subtitle: Text(s.url, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () {
                app.select(s);
                Navigator.pop(context);
              },
              trailing: IconButton(
                tooltip: 'Forget',
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  final ok = await confirmAction(
                    context,
                    title: 'Forget ${s.name}?',
                    body:
                        'This app forgets the server. To also remove this device on the server, revoke it there first.',
                    confirm: 'Forget',
                    destructive: true,
                  );
                  if (!ok) return;
                  await app.forget(s);
                  if (context.mounted) Navigator.pop(context);
                },
              ),
            ),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('Add a server'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PairScreen())),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Sessions run on the server with your own Claude Code login. remote-cl drives the regular interactive '
              'Claude Code, so usage counts the same as using it in a terminal.',
              style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Text(text, style: t.textTheme.titleSmall?.copyWith(color: t.colorScheme.primary)),
    );
  }
}

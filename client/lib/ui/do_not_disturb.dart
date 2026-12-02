import 'dart:async';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

const _durations = [
  (15, '15분'),
  (30, '30분'),
  (60, '1시간'),
  (180, '3시간'),
  (300, '5시간'),
  (720, '12시간'),
  (1440, '24시간'),
  (-1, '계속'),
];

String muteDescription(int until) {
  if (until == -1) return '계속';
  if (!muteActive(until)) return '꺼짐';
  final end = DateTime.fromMillisecondsSinceEpoch(until);
  return '${end.month}월 ${end.day}일 ${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}까지';
}

Future<void> editMute(
  BuildContext context, {
  required String name,
  required int until,
  required Future<void> Function(int) set,
}) async {
  final value = await showAppDialog<int>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(
        '방해 금지 · $name',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      children: [
        for (final (minutes, label) in _durations)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, minutes),
            child: Text(label),
          ),
        if (muteActive(until))
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 0),
            child: const Text('방해 금지 끄기'),
          ),
      ],
    ),
  );
  if (value != null && context.mounted) await guard(context, () => set(value));
}

class MuteSettingTile extends StatelessWidget {
  const MuteSettingTile({
    super.key,
    required this.name,
    required this.until,
    required this.set,
    this.enabled = true,
  });

  final String name;
  final int until;
  final Future<void> Function(int) set;
  final bool enabled;

  @override
  Widget build(BuildContext context) => ListTile(
    title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: Text(muteDescription(until)),
    trailing: Icon(
      muteActive(until)
          ? Icons.notifications_off_outlined
          : Icons.notifications_none_outlined,
      size: 18,
    ),
    enabled: enabled,
    onTap: enabled
        ? () => editMute(context, name: name, until: until, set: set)
        : null,
  );
}

/// Rebuilds at the next deadline even when no server sends an update.
class MuteExpiry extends StatefulWidget {
  const MuteExpiry({super.key, required this.deadlines, required this.builder});

  final Iterable<int> deadlines;
  final WidgetBuilder builder;

  @override
  State<MuteExpiry> createState() => _MuteExpiryState();
}

class _MuteExpiryState extends State<MuteExpiry> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(MuteExpiry oldWidget) {
    super.didUpdateWidget(oldWidget);
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    final now = DateTime.now().millisecondsSinceEpoch;
    int? next;
    for (final until in widget.deadlines) {
      if (until > now && (next == null || until < next)) next = until;
    }
    if (next != null) {
      _timer = Timer(Duration(milliseconds: next - now), () {
        if (!mounted) return;
        setState(() {});
        _schedule();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class MuteStatusIcon extends StatelessWidget {
  const MuteStatusIcon({super.key, required this.until});
  final int until;

  @override
  Widget build(BuildContext context) => MuteExpiry(
    deadlines: [until],
    builder: (context) => muteActive(until)
        ? Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Tooltip(
              message: '방해 금지 켜짐',
              child: Icon(
                Icons.notifications_off_outlined,
                size: 14,
                color: Palette.of(context).muted,
              ),
            ),
          )
        : const SizedBox.shrink(),
  );
}

class DoNotDisturbSettings extends StatelessWidget {
  const DoNotDisturbSettings({super.key, required this.current});
  final ServerConn current;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final servers = {...app.serverConnections, current};
    return ListenableBuilder(
      listenable: Listenable.merge(servers.toList()),
      builder: (context, _) => MuteExpiry(
        deadlines: [
          app.muteUntil,
          for (final conn in servers) ...[
            conn.info?.muteUntil ?? 0,
            for (final p in conn.projects) p.muteUntil,
            for (final s in conn.sessions.values) s.muteUntil,
          ],
        ],
        builder: (context) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MuteSettingTile(
              name: '앱 전체',
              until: app.muteUntil,
              set: app.setAppMute,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Text(
                '현재 기기의 모든 서버 알림을 끕니다. 연결이 끊긴 서버에는 다시 연결할 때 적용됩니다.',
                style: TextStyle(
                  fontSize: 12,
                  color: Palette.of(context).muted,
                ),
              ),
            ),
            for (final conn in servers) ...[
              const Divider(height: 1),
              MuteSettingTile(
                name: '서버 · ${conn.profile.label}',
                until: conn.info?.muteUntil ?? 0,
                enabled: conn.connected,
                set: (minutes) => conn.setMute('server', minutes),
              ),
              for (final p in conn.projects.where((p) => p.doNotDisturb))
                _projectTile(conn, p),
              for (final s in conn.sessions.values.where(
                (s) => muteActive(s.muteUntil),
              ))
                _sessionTile(conn, s),
              ListTile(
                title: const Text('프로젝트·세션의 방해 금지'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showPanel<void>(
                  context,
                  _ServerMuteTargets(conn: conn),
                  width: 560,
                  height: 640,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

MuteSettingTile _projectTile(ServerConn conn, Project p) => MuteSettingTile(
  name: '프로젝트 · ${p.name}',
  until: p.muteUntil,
  enabled: conn.connected,
  set: (minutes) => conn.setMute('project', minutes, id: p.id),
);

MuteSettingTile _sessionTile(ServerConn conn, SessionInfo s) => MuteSettingTile(
  name: '세션 · ${s.title}',
  until: s.muteUntil,
  enabled: conn.connected,
  set: (minutes) => conn.setMute('session', minutes, id: s.id),
);

class _ServerMuteTargets extends StatelessWidget {
  const _ServerMuteTargets({required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: PanelHeader(title: '방해 금지 · ${conn.profile.label}'),
    body: ListenableBuilder(
      listenable: conn,
      builder: (context, _) {
        final projects = conn.projects;
        final sessions = conn.sessions.values.toList();
        return MuteExpiry(
          deadlines: [
            ...projects.map((p) => p.muteUntil),
            ...sessions.map((s) => s.muteUntil),
          ],
          builder: (context) => ListView.builder(
            itemCount: projects.length + sessions.length,
            itemBuilder: (context, i) => i < projects.length
                ? _projectTile(conn, projects[i])
                : _sessionTile(conn, sessions[i - projects.length]),
          ),
        );
      },
    ),
  );
}

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'pair_screen.dart';
import 'share_server.dart';
import 'theme.dart';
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
    final p = Palette.of(context);
    return Scaffold(
      appBar: const PanelHeader(title: '설정'),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              const _Section('화면'),
              _Card(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        const Expanded(child: Text('테마')),
                        SegmentedButton<ThemeMode>(
                          segments: const [
                            ButtonSegment(value: ThemeMode.dark, label: Text('다크')),
                            ButtonSegment(value: ThemeMode.light, label: Text('라이트')),
                            ButtonSegment(value: ThemeMode.system, label: Text('시스템')),
                          ],
                          selected: {app.themeMode},
                          showSelectedIcon: false,
                          onSelectionChanged: (s) => app.setThemeMode(s.first),
                        ),
                      ],
                    ),
                  ),
                  SwitchListTile(
                    title: const Text('세션을 터미널로 열기'),
                    subtitle: const Text('채팅 대신 Claude Code 화면을 그대로 보여 줍니다. 세션마다 위쪽 버튼으로 바꿀 수 있습니다.'),
                    value: app.terminalDefault,
                    onChanged: app.setTerminalDefault,
                  ),
                ],
              ),
              const _Section('이 서버'),
              _Card(
                children: [
                  ListTile(
                    title: const Text('이름'),
                    subtitle: Text(conn.profile.label),
                    trailing: const Icon(Icons.edit_outlined, size: 16),
                    enabled: conn.connected,
                    onTap: () async {
                      final n = await promptText(context, title: '서버 이름', initial: conn.profile.label);
                      if (n == null || !context.mounted) return;
                      await guard(context, () => conn.renameServer(n));
                    },
                  ),
                  _Row('주소', conn.profile.url, selectable: true, monospace: true),
                  ListTile(
                    leading: const Icon(Icons.qr_code_2, size: 18),
                    title: const Text('다른 기기 연결'),
                    subtitle: Text(conn.profile.local ? '다른 기기에서 이 Mac의 Claude Code를 씁니다' : 'QR 코드나 링크로 다른 기기를 페어링합니다'),
                    enabled: conn.connected,
                    onTap: () async {
                      await showShareServer(context, conn);
                      if (mounted && conn.connected) setState(() => _devices = conn.devices());
                    },
                  ),
                  if (info != null) ...[
                    _Row('rcld', info.version),
                    if (info.claudeVersion != null) _Row('Claude Code', info.claudeVersion!),
                    _Row('프로젝트 폴더', info.projectsDir, monospace: true),
                    _Row('푸시 알림', info.pushEnabled ? '서버에서 켜짐' : '서버에 설정되지 않음'),
                  ],
                  _Row('서버 ID', conn.profile.serverId, selectable: true, monospace: true),
                ],
              ),
              const _Section('이 서버에 페어링된 기기'),
              _Card(
                children: [
                  if (_devices == null)
                    const Padding(padding: EdgeInsets.all(12), child: Text('연결되면 볼 수 있습니다'))
                  else
                    FutureBuilder(
                      future: _devices,
                      builder: (context, snap) {
                        final ds = snap.data;
                        if (ds == null)
                          return const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator());
                        return Column(
                          children: [
                            for (final d in ds)
                              ListTile(
                                leading: Icon(d.current ? Icons.laptop_mac : Icons.devices_other, size: 18),
                                title: Text(d.current ? '${d.name} (이 기기)' : d.name),
                                subtitle: Text(
                                  '페어링 ${ago(d.createdAt)} · 마지막 접속 ${ago(d.lastSeen)}${d.push ? ' · 푸시' : ''}',
                                ),
                                trailing: IconBtn(
                                  icon: Icons.link_off,
                                  tooltip: '해제',
                                  onPressed: () async {
                                    final ok = await confirmAction(
                                      context,
                                      title: '${d.name}을(를) 해제할까요?',
                                      body: '연결이 끊기고, 다시 쓰려면 새로 페어링해야 합니다.',
                                      confirm: '해제',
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
                ],
              ),
              const _Section('이 기기'),
              _Card(
                children: [
                  ListTile(
                    title: const Text('기기 이름'),
                    subtitle: Text(app.deviceName),
                    trailing: const Icon(Icons.edit_outlined, size: 16),
                    onTap: () async {
                      final n = await promptText(context, title: '기기 이름', initial: app.deviceName);
                      if (n == null || n.isEmpty) return;
                      await app.setDeviceName(n);
                      if (conn.connected && context.mounted) {
                        await guard(context, () => conn.call('device.rename', {'name': n}));
                      }
                    },
                  ),
                ],
              ),
              const _Section('서버'),
              _Card(
                children: [
                  for (final s in app.servers)
                    ListTile(
                      leading: Icon(
                        s.serverId == conn.profile.serverId ? Icons.radio_button_checked : Icons.radio_button_off,
                        size: 18,
                        color: s.serverId == conn.profile.serverId ? p.accent : null,
                      ),
                      title: Text(s.label),
                      subtitle: Text(s.local ? '앱에 들어 있는 rcld' : s.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () {
                        app.select(s);
                        Navigator.pop(context);
                      },
                      trailing: IconBtn(
                        icon: Icons.delete_outline,
                        tooltip: '잊기',
                        onPressed: () async {
                          final ok = await confirmAction(
                            context,
                            title: '${s.name}을(를) 잊을까요?',
                            body: '이 앱에서 서버 정보를 지웁니다. 서버 쪽 기기 목록에서도 빼려면 먼저 해제하세요.',
                            confirm: '잊기',
                            destructive: true,
                          );
                          if (!ok) return;
                          await app.forget(s);
                          if (context.mounted) Navigator.pop(context);
                        },
                      ),
                    ),
                  if (LocalServer.supported && app.localServer == null)
                    ListTile(
                      leading: const Icon(Icons.laptop_mac, size: 18),
                      title: const Text('이 Mac에서 실행'),
                      subtitle: const Text('앱에 들어 있는 rcld를 띄워 연결합니다'),
                      onTap: () async {
                        await guard(context, app.useLocal);
                        if (context.mounted) Navigator.pop(context);
                      },
                    ),
                  ListTile(
                    leading: const Icon(Icons.add, size: 18),
                    title: const Text('서버 추가'),
                    onTap: () => showPanel(context, const PairScreen(), width: 620, height: 600),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(
                  '세션은 서버에서 그 서버의 Claude Code 로그인으로 실행됩니다. 일반 대화형 Claude Code를 쓰므로 사용량은 터미널에서 쓸 때와 같습니다.',
                  style: TextStyle(fontSize: 12, color: p.muted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;

  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.fromLTRB(4, 20, 4, 8), child: SectionLabel(text));
}

class _Card extends StatelessWidget {
  const _Card({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: p.panel,
        border: Border.all(color: p.border),
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.k, this.v, {this.selectable = false, this.monospace = false});
  final String k;
  final String v;
  final bool selectable;
  final bool monospace;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final style = monospace ? mono(context) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            child: Text(k, style: TextStyle(color: p.muted)),
          ),
          Expanded(
            child: selectable ? SelectableText(v, style: style) : Text(v, style: style),
          ),
        ],
      ),
    );
  }
}

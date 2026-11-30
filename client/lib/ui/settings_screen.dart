import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../data/storage.dart';
import '../state/app_state.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'keybindings.dart';
import 'pair_screen.dart';
import 'share_server.dart';
import 'theme_editor.dart';
import 'theme.dart';
import 'widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.conn, this.commands = const []});
  final ServerConn conn;

  /// The app's menu commands, for editing their shortcuts (desktop).
  final List<(String, Command)> commands;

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

  int _category = 0;

  /// On a phone, the category open (null: the list of them).
  int? _phoneCategory;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final conn = widget.conn;
    final info = conn.info;
    final p = Palette.of(context);
    final categories = <(IconData, String, List<Widget> Function())>[
      (
        Icons.palette_outlined,
        '화면',
        () => [
          const _Section('모드'),
          Align(
            alignment: Alignment.centerLeft,
            child: SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(value: ThemeMode.dark, label: Text('다크')),
                ButtonSegment(value: ThemeMode.light, label: Text('라이트')),
                ButtonSegment(value: ThemeMode.system, label: Text('시스템 따라가기')),
              ],
              selected: {app.themeMode},
              showSelectedIcon: false,
              onSelectionChanged: (s) => app.setThemeMode(s.first),
            ),
          ),
          if (app.themeMode == ThemeMode.system)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '시스템이 다크일 때는 ${app.darkTheme.name}, 라이트일 때는 ${app.lightTheme.name}을(를) 씁니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
          const _Section('테마'),
          const ThemePicker(),
          const _Section('분할 화면'),
          _Card(
            children: [const Padding(padding: EdgeInsets.fromLTRB(16, 12, 16, 12), child: DimSetting())],
          ),
          const _Section('진단'),
          _Card(
            children: [
              SwitchListTile(
                title: const Text('렌더링 성능 그래프'),
                subtitle: const Text(
                  '위 그래프는 GPU가 그리는 시간, 아래는 앱이 화면을 만드는 시간입니다. 빨간 막대가 튀면 그 프레임이 늦었습니다. 앱을 다시 열면 꺼집니다.',
                ),
                value: app.performanceOverlay,
                onChanged: app.setPerformanceOverlay,
              ),
            ],
          ),
          const _Section('세션'),
          _Card(
            children: [
              if (!kIsWeb && Platform.isMacOS)
                SwitchListTile(
                  title: const Text('macOS 기본 전체 화면 사용'),
                  subtitle: const Text(
                    '끄면 전체 화면이 창을 화면 가득 채우는 방식이 됩니다(iTerm2와 같은 방식). ProMotion 화면의 macOS 전체 화면에서는 시스템이 화면을 덜 갱신해 스크롤이 끊깁니다.',
                  ),
                  value: app.nativeFullScreen,
                  onChanged: app.setNativeFullScreen,
                ),
              SwitchListTile(
                title: const Text('세션을 터미널로 열기'),
                subtitle: const Text('채팅 대신 Claude Code 화면을 그대로 보여 줍니다. 세션마다 위쪽 버튼으로 바꿀 수 있습니다.'),
                value: app.terminalDefault,
                onChanged: app.setTerminalDefault,
              ),
            ],
          ),
        ],
      ),
      (
        Icons.terminal,
        '터미널',
        () => [
          const _Section('색'),
          const TerminalThemePicker(),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('앱 테마와 따로 고를 수 있습니다. 새 색 조합은 화면 → 테마에서 만듭니다.', style: TextStyle(fontSize: 12, color: p.muted)),
          ),
          const _Section('글꼴'),
          _Card(
            children: [const Padding(padding: EdgeInsets.fromLTRB(16, 8, 16, 12), child: TerminalSettings())],
          ),
        ],
      ),
      (
        Icons.dns_outlined,
        '이 서버',
        () => [
          const _Section('이 서버'),
          _Card(
            children: [
              ListTile(
                title: const Text('별칭'),
                subtitle: Text(
                  conn.profile.alias ?? '없음 · 이 기기에서만 쓰는 이름입니다',
                  style: conn.profile.alias == null ? TextStyle(color: p.muted) : null,
                ),
                trailing: const Icon(Icons.edit_outlined, size: 16),
                onTap: () => editAlias(context, conn.profile),
              ),
              ListTile(
                title: const Text('서버 이름'),
                subtitle: Text(conn.profile.name.isEmpty ? conn.profile.label : conn.profile.name),
                trailing: const Icon(Icons.edit_outlined, size: 16),
                enabled: conn.connected,
                onTap: () async {
                  final n = await promptText(
                    context,
                    title: '서버 이름',
                    initial: conn.profile.name,
                    hint: '이 서버에 연결된 모든 기기에 보입니다',
                  );
                  if (n == null || !context.mounted) return;
                  await guard(context, () => conn.renameServer(n));
                },
              ),
              _Row('주소', conn.profile.url, selectable: true, monospace: true),
              if (info != null)
                ListTile(
                  title: const Text('쉬는 세션 끄기'),
                  subtitle: Text(
                    '이 시간 동안 아무 일도 없는 세션의 Claude를 끄고, 다음 메시지에서 다시 켭니다. '
                    '서브에이전트·백그라운드 작업·워크플로가 돌거나 공유한 포트가 있으면 끄지 않습니다.',
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                  trailing: DropdownButton<int>(
                    value: _idleChoices.any((c) => c.$1 == info.idleStopMinutes) ? info.idleStopMinutes : null,
                    hint: Text('${info.idleStopMinutes}분'),
                    underline: const SizedBox.shrink(),
                    onChanged: conn.connected
                        ? (v) {
                            if (v != null) guard(context, () => conn.setIdleStop(v));
                          }
                        : null,
                    items: [for (final (m, label) in _idleChoices) DropdownMenuItem(value: m, child: Text(label))],
                  ),
                ),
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
                    if (ds == null) return const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator());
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
        ],
      ),
      (
        Icons.devices_outlined,
        '이 기기',
        () => [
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
        ],
      ),
      if (isDesktop) (Icons.keyboard_outlined, '단축키', () => [KeybindingsSettings(commands: widget.commands)]),
      (
        Icons.swap_horiz,
        '서버 목록',
        () => [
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
    ];
    // A phone: the categories as a list, each opening on its own, as in
    // the phone's own settings; back returns to the list.
    if (MediaQuery.sizeOf(context).width < 600) {
      final open = _phoneCategory;
      return PopScope(
        canPop: open == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) setState(() => _phoneCategory = null);
        },
        child: Scaffold(
          appBar: AppBar(title: Text(open == null ? '설정' : categories[open].$2)),
          body: open == null
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  children: [
                    _Card(
                      children: [
                        for (final (i, (icon, label, _)) in categories.indexed) ...[
                          if (i > 0) Divider(height: 1, indent: 56, color: p.border),
                          ListTile(
                            leading: Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(8)),
                              child: Icon(icon, size: 17, color: p.accent),
                            ),
                            title: Text(label),
                            subtitle: switch (_summary(label, app, conn)) {
                              final s? => Text(s, maxLines: 1, overflow: TextOverflow.ellipsis),
                              null => null,
                            },
                            trailing: Icon(Icons.chevron_right, color: p.muted),
                            onTap: () => setState(() => _phoneCategory = i),
                          ),
                        ],
                      ],
                    ),
                  ],
                )
              : ListView(
                  key: ValueKey(open),
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
                  children: categories[open].$3(),
                ),
        ),
      );
    }
    return Scaffold(
      appBar: const PanelHeader(title: '설정'),
      body: LayoutBuilder(
        builder: (context, box) {
          final (_, title, content) = categories[_category];
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                width: 200,
                decoration: BoxDecoration(
                  color: p.panel,
                  border: Border(right: BorderSide(color: p.border)),
                ),
                child: ListView(
                  padding: const EdgeInsets.all(8),
                  children: [
                    for (final (i, (icon, label, _)) in categories.indexed)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Material(
                          color: i == _category ? p.select : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => setState(() => _category = i),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                              child: Row(
                                children: [
                                  Icon(icon, size: 16, color: i == _category ? p.text : p.muted),
                                  const SizedBox(width: 10),
                                  Text(
                                    label,
                                    style: TextStyle(
                                      color: i == _category ? p.text : p.muted,
                                      fontWeight: i == _category ? FontWeight.w500 : null,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  key: ValueKey(title),
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                  children: content(),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// A line under a category in the phone's list: what is set there now.
String? _summary(String category, AppState app, ServerConn conn) => switch (category) {
  '화면' => switch (app.themeMode) {
    ThemeMode.dark => '다크 · ${app.darkTheme.name}',
    ThemeMode.light => '라이트 · ${app.lightTheme.name}',
    ThemeMode.system => '시스템 따라가기',
  },
  '터미널' => '${app.terminalPrefs.fontFamily} · ${app.terminalPrefs.fontSize.round()}pt',
  '이 서버' => conn.profile.label,
  '이 기기' => app.deviceName,
  '서버 목록' => '${app.servers.length}개',
  _ => null,
};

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
    // A Material, so the list tiles in it show their hover and ink.
    return Material(
      color: p.panel,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: p.border),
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

/// Asks for [p]'s alias: what this device calls the server. Empty takes
/// it away, back to the server's own name.
Future<void> editAlias(BuildContext context, ServerProfile p) async {
  final app = AppScope.read(context);
  final a = await promptText(
    context,
    title: '서버 별칭',
    initial: p.alias ?? '',
    label: '별칭',
    hint: p.name.isEmpty ? '이 기기에서만 쓰는 이름' : '비우면 "${p.name}"(으)로 보입니다',
  );
  if (a == null) return;
  await app.setAlias(p, a);
}

/// How long a session may sit idle before its Claude is stopped.
const _idleChoices = [(0, '끄지 않음'), (15, '15분'), (30, '30분'), (60, '1시간'), (120, '2시간'), (360, '6시간'), (1440, '하루')];

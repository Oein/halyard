
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../app.dart';
import '../core/dial.dart';
import '../core/models.dart';
import '../data/storage.dart';
import '../platform/app_version.dart';
import '../platform/notifications.dart';
import '../state/app_state.dart';
import '../platform/tray.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import '../state/usage_rows.dart';
import 'accounts.dart';
import 'agent_settings.dart';
import 'desktop_chrome.dart';
import 'do_not_disturb.dart';
import 'keybindings.dart';
import 'pair_screen.dart';
import 'plugin_guide.dart';
import 'share_server.dart';
import 'theme_editor.dart';
import 'theme.dart';
import 'update.dart';
import 'usage.dart';
import 'widgets.dart';
import '../platform/os.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.conn, this.commands = const []});
  final ServerConn conn;

  /// The app's menu commands, for editing their shortcuts (desktop).
  final List<(String, Command)> commands;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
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
          if (!isDesktop) ...[
            const _Section('화면 배율'),
            _Card(children: [_MobileZoomSetting(app: app)]),
          ],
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
          const _Section('첨부 파일'),
          _Card(
            children: [
              SwitchListTile(
                title: const Text('이미지를 WebP로 업로드'),
                subtitle: const Text('채팅에 첨부하는 이미지를 WebP(품질 95)로 변환합니다. 변환할 수 없는 이미지는 원본을 올립니다.'),
                value: app.uploadImagesAsWebp,
                onChanged: app.setUploadImagesAsWebp,
              ),
              if (isDesktop)
                ListTile(
                  title: const Text('기본 파일 편집기'),
                  subtitle: const Text('채팅의 파일 링크에 사용합니다. 원격 파일은 사본으로 열립니다.'),
                  trailing: _SettingsDropdown<FileEditor>(
                    value: app.fileEditor,
                    onChanged: (editor) {
                      if (editor != null) app.setFileEditor(editor);
                    },
                    items: const [
                      DropdownMenuItem(value: FileEditor.preview, child: Text('앱에서 보기')),
                      DropdownMenuItem(value: FileEditor.vscode, child: Text('VS Code')),
                      DropdownMenuItem(value: FileEditor.cursor, child: Text('Cursor')),
                    ],
                  ),
                ),
            ],
          ),
          const _Section('세션'),
          _Card(
            children: [
              if (AppTray.supported)
                SwitchListTile(
                  title: Text(Os.isMacOS ? '창을 닫아도 메뉴 막대에 남기' : '창을 닫아도 알림 영역에 남기'),
                  subtitle: const Text('창을 닫으면 앱이 아이콘으로 남아 계속 돌고, 알림도 계속 옵니다. 아이콘 메뉴에서 다시 열거나 종료합니다.'),
                  value: app.keepInTray,
                  onChanged: app.setKeepInTray,
                ),
              if (!kIsWeb && Os.isMacOS)
                SwitchListTile(
                  title: const Text('macOS 기본 전체 화면 사용'),
                  subtitle: const Text(
                    '켜 두면 전체 화면이 별도 공간(Space)으로 넘어갑니다. 끄면 지금 공간에서 창이 화면을 가득 채웁니다(iTerm2와 같은 방식). ProMotion 화면에서 전체 화면 스크롤이 끊기면 꺼 보세요.',
                  ),
                  value: app.nativeFullScreen,
                  onChanged: app.setNativeFullScreen,
                ),
              SwitchListTile(
                title: const Text('계정 표시를 크게 보기'),
                subtitle: const Text('에이전트 아이콘 자리에 계정 표시를 크게 그리고, 에이전트 아이콘은 오른쪽 위에 작게 붙입니다. 이 기기에만 적용됩니다.'),
                value: app.swapAccountBadge,
                onChanged: app.setSwapAccountBadge,
              ),
              SwitchListTile(
                title: const Text('세션을 터미널로 열기'),
                subtitle: const Text('채팅 대신 에이전트의 터미널 화면을 그대로 보여 줍니다. 세션마다 위쪽 버튼으로 바꿀 수 있습니다.'),
                value: app.terminalDefault,
                onChanged: app.setTerminalDefault,
              ),
              SwitchListTile(
                title: const Text('새 세션에서 권한 건너뛰기'),
                subtitle: const Text('새 세션은 도구 실행 권한을 묻지 않는 모드로 시작합니다.'),
                value: app.bypassPermissionsByDefault,
                onChanged: app.setBypassPermissionsByDefault,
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
              if (conn.connected && conn.profile.direct.isNotEmpty)
                _Row(
                  '연결 경로',
                  switch ((conn.route, conn.routeUrl)) {
                    (LinkRoute.lan, final String url) => '${routeLabel(LinkRoute.lan, url)} (${hostPort(url)})',
                    (LinkRoute.tunnel, final String url) => routeLabel(LinkRoute.tunnel, url),
                    _ => '',
                  },
                ),
              MuteExpiry(
                deadlines: [info?.muteUntil ?? 0],
                builder: (_) => MuteSettingTile(
                  name: '이 서버 방해 금지',
                  until: info?.muteUntil ?? 0,
                  enabled: conn.connected,
                  set: (minutes) => conn.setMute('server', minutes),
                ),
              ),
              if (info != null)
                ListTile(
                  title: const Text('쉬는 세션 끄기'),
                  subtitle: Text(
                    '이 시간 동안 사용하지 않는 세션을 멈추고, 다음 메시지에서 다시 켭니다. '
                    '서브에이전트·백그라운드 작업·워크플로가 돌거나 공유한 포트가 있으면 끄지 않습니다.',
                  ),
                  trailing: _SettingsDropdown<int>(
                    value: _idleChoices.any((c) => c.$1 == info.idleStopMinutes) ? info.idleStopMinutes : null,
                    hint: Text('${info.idleStopMinutes}분'),
                    onChanged: conn.connected
                        ? (v) {
                            if (v != null) guard(context, () => conn.setIdleStop(v));
                          }
                        : null,
                    items: [for (final (m, label) in _idleChoices) DropdownMenuItem(value: m, child: Text(label))],
                  ),
                ),
              if (info != null && info.sailfiles)
                SwitchListTile(
                  title: const Text('Docker 모드'),
                  subtitle: Text(
                    info.dockerProblem != null && !info.dockerMode
                        ? info.dockerProblem!
                        : '새 세션을 세션마다 따로 띄운 Docker 컨테이너에서 실행합니다. 개발 환경은 프로젝트의 Sailfile로 정하고, '
                              '서버에는 프로젝트 파일만 둡니다. 이미 만든 세션은 만들 때의 방식 그대로 실행합니다.'
                              '${info.dockerProblem != null ? '\n${info.dockerProblem}' : ''}',
                  ),
                  value: info.dockerMode,
                  onChanged: conn.connected && (info.dockerMode || info.dockerProblem == null)
                      ? (v) => guard(context, () => conn.setDockerMode(v))
                      : null,
                ),
              if (info != null && info.sailfiles && (info.dockerMode || info.containerRetentionMinutes > 0))
                ListTile(
                  title: const Text('멈춘 컨테이너 자동 삭제'),
                  subtitle: const Text(
                    '세션이 멈춘 뒤 이 시간이 지나면 그 세션의 컨테이너를 지워 디스크를 비웁니다. 세션과 프로젝트 파일은 그대로이고, '
                    '다시 시작하면 Sailfile로 컨테이너를 새로 만듭니다. 컨테이너 안에만 설치해 둔 것은 사라집니다.',
                  ),
                  trailing: _SettingsDropdown<int>(
                    value: _containerChoices.any((c) => c.$1 == info.containerRetentionMinutes)
                        ? info.containerRetentionMinutes
                        : null,
                    hint: Text('${info.containerRetentionMinutes}분'),
                    onChanged: conn.connected
                        ? (v) {
                            if (v != null) guard(context, () => conn.setContainerRetention(v));
                          }
                        : null,
                    items: [
                      for (final (m, label) in _containerChoices) DropdownMenuItem(value: m, child: Text(label)),
                    ],
                  ),
                ),
              ListTile(
                title: const Text('다른 기기 연결'),
                subtitle: Text(
                  conn.profile.local
                      ? '다른 기기에서 ${LocalServer.thisComputer}의 에이전트를 씁니다'
                      : 'QR 코드나 링크로 다른 기기를 페어링합니다',
                ),
                trailing: const Icon(Icons.qr_code_2, size: 16),
                enabled: conn.connected,
                onTap: () => showShareServer(context, conn),
              ),
              if (info != null) ...[
                _Row('Sailboat', info.version),
                if (info.claudeVersion != null) _Row('Claude Code', info.claudeVersion!),
                _Row(
                  '프로젝트 폴더',
                  info.projectsDir,
                  monospace: true,
                  onEdit: () async {
                    final v = await promptText(
                      context,
                      title: '프로젝트 폴더',
                      initial: info.projectsDir,
                      label: '서버의 폴더',
                      hint: '~/projects · 비우면 설정 파일의 폴더',
                      confirm: '바꾸기',
                    );
                    if (v != null && context.mounted) await guard(context, () => conn.setProjectsDir(v));
                  },
                ),
                _Row('푸시 알림', info.pushEnabled ? '서버에서 켜짐' : '서버에 설정되지 않음'),
              ],
              _Row('서버 ID', conn.profile.serverId, selectable: true, monospace: true),
            ],
          ),
          const _Section('연결된 기기'),
          _Card(children: [_ServerDevices(conn: conn)]),
        ],
      ),
      if (!conn.isGuest)
        (
          Icons.extension_outlined,
          '플러그인',
          () => [
            const _Section('플러그인 만들기'),
            _Card(
              children: [
                ListTile(
                  leading: Icon(Icons.menu_book_outlined, color: p.accent),
                  title: const Text('플러그인 제작 가이드'),
                  subtitle: const Text('API v1 · 예제와 규격을 AI용으로 복사하거나 Markdown 파일로 저장합니다.'),
                  trailing: const Icon(Icons.chevron_right, size: 18),
                  onTap: () => showPanel(context, PluginGuide(conn: conn), width: 900, height: 720),
                ),
              ],
            ),
            const _Section('이 서버의 플러그인'),
            const Text('신뢰하는 플러그인만 켜세요. 이 기기에서만 적용되며 내용이 변경되면 다시 켜야 합니다. 에이전트 교체는 새 세션에 적용됩니다.'),
            const SizedBox(height: 12),
            ListenableBuilder(
              listenable: conn,
              builder: (context, _) => _Card(
                children: [
                  if (conn.plugins.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(conn.connected ? '사용할 수 있는 플러그인이 없습니다.' : '서버에 연결하면 설치된 플러그인이 표시됩니다.'),
                    ),
                  for (final plugin in conn.plugins)
                    SwitchListTile(
                      title: Text("${plugin['name']} · ${plugin['version']}"),
                      subtitle: Text(
                        [
                          "${plugin['id']}",
                          if (plugin['description'] case final String description when description.isNotEmpty)
                            description,
                          for (final a in (plugin['agents'] as List? ?? const []).whereType<Map>())
                            "에이전트 · ${a['name']}${a['replaces'] == null || a['replaces'] == '' ? '' : ' (${a['replaces']} 대체)'}",
                          for (final view in (plugin['views'] as List? ?? const []).whereType<Map>())
                            "화면 · ${view['target']}",
                          if (plugin['actions'] case final List actions when actions.isNotEmpty)
                            "서버 작업 · ${actions.join(', ')}",
                          if (conn.profile.pluginDigests.containsKey(plugin['id']) && !conn.pluginEnabled(plugin))
                            '변경됨 · 다시 켜려면 내용을 확인하세요.',
                        ].join('\n'),
                      ),
                      value: conn.pluginEnabled(plugin),
                      onChanged: (enabled) => guard(context, () => conn.setPluginEnabled(plugin, enabled)),
                    ),
                ],
              ),
            ),
          ],
        ),
      if (!conn.isGuest && conn.agents.isNotEmpty)
        (Icons.smart_toy_outlined, '에이전트', () => [AgentSettings(conn: conn)]),
      if (conn.hasAccounts) (Icons.person_outline, 'Claude 계정', () => [AccountsSettings(conn: conn)]),
      if (conn.usageCandidates().isNotEmpty || conn.profile.hiddenUsage.isNotEmpty || info?.claudeUsageAuto != null)
        (Icons.data_usage, '사용량', () => [UsageSettings(conn: conn)]),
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
      (Icons.notifications_outlined, '알림', () => [
        const _Section('방해 금지'),
        _Card(children: [DoNotDisturbSettings(current: conn)]),
        const NotificationSettings(),
      ]),
      if (isDesktop)
        (Icons.keyboard_outlined, '단축키', () => [const _Section('단축키'), KeybindingsSettings(commands: widget.commands)]),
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
                  // One line like its address; the whole name on hover or a
                  // long press.
                  title: Tooltip(
                    message: s.label,
                    waitDuration: rowTooltipWait,
                    child: Text(s.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  subtitle: Text(s.local ? '앱에 들어 있는 sailboat' : s.url, maxLines: 1, overflow: TextOverflow.ellipsis),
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
                  leading: const Icon(Icons.computer, size: 18),
                  title: Text('${LocalServer.thisComputer}에서 실행'),
                  subtitle: const Text('앱에 들어 있는 Sailboat를 띄워 연결합니다'),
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
              '세션은 서버에서 선택한 에이전트의 로그인으로 실행됩니다. 사용량은 서버의 터미널에서 같은 에이전트를 쓸 때와 같습니다.',
              style: TextStyle(fontSize: 12, color: p.muted),
            ),
          ),
        ],
      ),
      (
        Icons.info_outline,
        '정보',
        () => [
          const _Section('버전'),
          _Card(
            children: [
              _Row('Halyard', AppVersion.text.isEmpty ? '알 수 없음' : AppVersion.text, selectable: true),
              _Row('Sailboat', info?.version ?? '서버에 연결되면 보입니다', selectable: info != null),
              if (info?.claudeVersion case final v?) _Row('Claude Code', v, selectable: true),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Halyard는 이 앱, Sailboat와 Claude Code는 ${conn.profile.label}에서 돌고 있는 버전입니다.',
              style: TextStyle(fontSize: 12, color: p.muted),
            ),
          ),
          if (app.updater.enabled) ...[
            const _Section('업데이트'),
            _Card(children: [UpdateSettings(app: app)]),
          ],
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
                            trailing: Icon(Icons.chevron_right, size: 16, color: p.muted),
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
                        child: HoverTile(
                          chevron: false,
                          selected: i == _category,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                          onTap: () => setState(() => _category = i),
                          child: Row(
                            children: [
                              Icon(icon, size: 16, color: i == _category ? p.text : p.muted),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: i == _category ? p.text : p.muted,
                                    fontWeight: i == _category ? FontWeight.w500 : null,
                                  ),
                                ),
                              ),
                            ],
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

class _ServerDevices extends StatefulWidget {
  const _ServerDevices({required this.conn});

  final ServerConn conn;

  @override
  State<_ServerDevices> createState() => _ServerDevicesState();
}

class _ServerDevicesState extends State<_ServerDevices> {
  Future<List<DeviceInfo>>? _devices;
  bool _connected = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _load();
    widget.conn.addListener(_changed);
  }

  @override
  void didUpdateWidget(_ServerDevices oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conn == widget.conn) return;
    oldWidget.conn.removeListener(_changed);
    _load();
    widget.conn.addListener(_changed);
  }

  @override
  void dispose() {
    widget.conn.removeListener(_changed);
    super.dispose();
  }

  void _load() {
    final conn = widget.conn;
    _connected = conn.connected;
    _revision = conn.deviceListRevision;
    _devices = _connected ? conn.devices() : null;
  }

  void _changed() {
    final conn = widget.conn;
    if (_connected != conn.connected || _revision != conn.deviceListRevision) setState(_load);
  }

  Future<void> _revoke(DeviceInfo device) async {
    final conn = widget.conn;
    final confirmed = await confirmAction(
      context,
      title: '${device.name}의 연결을 해제할까요?',
      body: '현재 연결이 끊기고 페어링이 해제됩니다. 다시 연결하려면 새로 페어링해야 합니다.',
      confirm: '연결 해제',
      destructive: true,
    );
    if (!confirmed || !mounted || widget.conn != conn) return;
    final success = await guard(context, () async {
      await conn.revokeDevice(device.id);
      return true;
    });
    if (success == true && mounted && widget.conn == conn) setState(_load);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    if (!_connected) {
      return const ListTile(title: Text('서버에 연결되면 기기를 볼 수 있습니다'));
    }
    return FutureBuilder(
      future: _devices,
      builder: (context, snap) {
        final devices = snap.data;
        final online = devices?.where((d) => d.connected == true).length;
        final orderKnown = devices?.any((d) => d.connected != null) ?? false;
        return Column(
          children: [
            ListTile(
              title: Text(orderKnown ? '접속 중 $online대' : '페어링된 기기'),
              trailing: IconBtn(icon: Icons.refresh, tooltip: '기기 목록 새로고침', onPressed: () => setState(_load)),
            ),
            if (snap.hasError)
              const ListTile(title: Text('기기 목록을 불러오지 못했습니다'))
            else if (devices == null)
              const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator())
            else if (devices.isEmpty)
              const ListTile(title: Text('페어링된 기기가 없습니다'))
            else
              for (final d in [...devices.where((d) => d.connected == true), ...devices.where((d) => d.connected != true)])
                ListTile(
                  leading: Icon(d.current ? Icons.laptop_mac : Icons.devices_other, size: 18),
                  title: Text(d.current ? '${d.name} (이 기기)' : d.name),
                  subtitle: Text([
                    if (d.guest) '손님 (공유받은 것만)',
                    switch (d.connected) {true => '접속 중', false => '오프라인', null => '접속 상태 확인 불가'},
                    if (d.lastSeen != null) '마지막 접속 ${ago(d.lastSeen)}',
                    if (d.push) '푸시',
                  ].join(' · ')),
                  trailing: IconBtn(
                    icon: Icons.link_off,
                    color: p.muted,
                    tooltip: '${d.name} 연결 해제',
                    onPressed: () => _revoke(d),
                  ),
                ),
          ],
        );
      },
    );
  }
}

class _SettingsDropdown<T> extends StatefulWidget {
  const _SettingsDropdown({required this.value, required this.items, required this.onChanged, this.hint});

  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final Widget? hint;

  @override
  State<_SettingsDropdown<T>> createState() => _SettingsDropdownState<T>();
}

class _SettingsDropdownState<T> extends State<_SettingsDropdown<T>> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DropdownButton<T>(
    value: widget.value,
    hint: widget.hint,
    items: widget.items,
    focusNode: _focus,
    underline: const SizedBox.shrink(),
    style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.normal),
    onChanged: widget.onChanged == null
        ? null
        : (value) {
            _focus.unfocus();
            widget.onChanged!(value);
          },
  );
}

class _MobileZoomSetting extends StatelessWidget {
  const _MobileZoomSetting({required this.app});

  final AppState app;
  static const _scales = [0.75, 0.8, 0.9, 1.0, 1.1, 1.25];

  static String _percent(double scale) => '${(scale * 100).round()}%';

  @override
  Widget build(BuildContext context) => ListTile(
    title: const Text('앱 화면 크기'),
    trailing: _SettingsDropdown<double>(
      value: _scales.contains(app.zoom) ? app.zoom : null,
      hint: Text(_percent(app.zoom)),
      onChanged: (scale) {
        if (scale != null) app.setZoom(scale);
      },
      items: [
        for (final scale in _scales)
          DropdownMenuItem(value: scale, child: Text(scale == 1 ? '100% (기본)' : _percent(scale))),
      ],
    ),
  );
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
  '플러그인' => conn.plugins.isEmpty ? '제작 가이드와 예제' : '${conn.plugins.length}개 중 ${conn.enabledPlugins.length}개 사용 중',
  '에이전트' => conn.installedAgents.map((a) => a.name).join(', '),
  'Claude 계정' => conn.accounts.byId(conn.accounts.defaultId)?.name,
  '사용량' => switch ([
    if (conn.info?.claudeUsageAuto == false) 'Claude 자동 조회 꺼짐',
    if (conn.profile.hiddenUsage.isNotEmpty) '${conn.profile.hiddenUsage.length}개 숨김',
  ]) {
    [] => null,
    final set => set.join(' · '),
  },
  '이 기기' => app.deviceName,
  '알림' =>
    !Notifications.instance.supported
        ? '이 기기에서는 지원하지 않음'
        : switch (AlertKind.values.where(app.notifyOn).length) {
            0 => '모두 꺼짐',
            final n when n == AlertKind.values.length => '모두 켜짐',
            final n => '$n개 켜짐',
          },
  '서버 목록' => '${app.servers.length}개',
  '정보' => AppVersion.text.isEmpty ? null : 'Halyard ${AppVersion.text}',
  _ => null,
};

/// Which alerts become notifications, and a sample to see how they look.
class NotificationSettings extends StatelessWidget {
  const NotificationSettings({super.key});

  static const kinds = [
    (AlertKind.done, '작업 완료', '에이전트가 한 차례 작업을 마쳤을 때'),
    (AlertKind.background, '응답 완료 · 백그라운드 진행 중', '답은 끝났지만 서브에이전트나 워크플로가 아직 돌 때'),
    (AlertKind.question, '질문', '에이전트가 묻거나 선택을 기다릴 때'),
    (AlertKind.permission, '권한 요청', '도구 실행이나 폴더 신뢰를 허락받아야 할 때'),
    (AlertKind.error, '오류로 중단', '오류 때문에 작업이 멈췄을 때'),
  ];

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final p = Palette.of(context);
    final n = Notifications.instance;
    if (!n.supported) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Section('알림'),
          Text('알림은 macOS, Android, Windows 앱에서 지원합니다.', style: TextStyle(fontSize: 12, color: p.muted)),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _Section('알림'),
        _Card(
          children: [
            for (final (kind, title, subtitle) in kinds)
              SwitchListTile(
                title: Text(title),
                subtitle: Text(subtitle),
                value: app.notifyOn(kind),
                onChanged: (on) => app.setNotify(kind, on),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            '앱을 보고 있지 않거나 다른 세션을 보고 있을 때 알립니다. 알림을 누르면 그 세션이 열립니다.',
            style: TextStyle(fontSize: 12, color: p.muted),
          ),
        ),
        const _Section('테스트'),
        _Card(
          children: [
            ListTile(
              title: const Text('테스트 알림 보내기'),
              subtitle: const Text('알림이 어떻게 보이는지 바로 띄워 봅니다'),
              trailing: const Icon(Icons.send_outlined, size: 16),
              onTap: () async {
                if (await n.sendTest() || !context.mounted) return;
                showToast(context, '알림 권한이 없습니다. 시스템 설정에서 Halyard의 알림을 허용해 주세요.');
              },
            ),
          ],
        ),
      ],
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
  const _Row(this.k, this.v, {this.selectable = false, this.monospace = false, this.onEdit});
  final String k;
  final String v;
  final bool selectable;
  final bool monospace;

  /// A value that can be changed: the row opens an editor on a click.
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final style = monospace ? mono(context) : null;
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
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
          if (onEdit != null) Icon(Icons.edit_outlined, size: 14, color: p.muted),
        ],
      ),
    );
    if (onEdit == null) return row;
    return InkWell(onTap: onEdit, child: row);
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
const _containerChoices = [
  (0, '삭제하지 않음'),
  (60, '1시간 뒤'),
  (360, '6시간 뒤'),
  (1440, '하루 뒤'),
  (4320, '3일 뒤'),
  (10080, '7일 뒤'),
  (43200, '30일 뒤'),
];
const _idleChoices = [(0, '끄지 않음'), (15, '15분'), (30, '30분'), (60, '1시간'), (120, '2시간'), (360, '6시간'), (1440, '하루')];

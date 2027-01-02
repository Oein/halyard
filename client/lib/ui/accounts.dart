// The server's Claude accounts: adding one (the usual Claude Code login,
// with its page opened on this device), choosing the one new sessions run
// on, moving a session to another, and removing one.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounts.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import 'account_badge.dart';
import 'agent_icon.dart';
import 'choice_dialog.dart';
import 'reorder_list.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'usage.dart' show planLabel, windowLabel;
import 'widgets.dart';

/// What tells an account apart besides its name: its email (when it is
/// called something else) and its plan.
String accountDetail(ClaudeAccount a) => [
  if (a.label.isNotEmpty && a.email.isNotEmpty) a.email,
  if (a.authMethod.isNotEmpty) 'claude.ai 로그인이 아님 (${a.authMethod})',
  if (a.plan.isNotEmpty) planLabel(a.plan),
  if (a.isMain) '서버 터미널과 함께 씀',
].join(' · ');

/// The settings page of the accounts.
class AccountsSettings extends StatefulWidget {
  const AccountsSettings({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<AccountsSettings> createState() => _AccountsSettingsState();
}

class _AccountsSettingsState extends State<AccountsSettings> {
  bool _busy = false;

  /// Whether the accounts turned off are listed.
  bool _showOff = false;

  ServerConn get conn => widget.conn;

  @override
  void initState() {
    super.initState();
    // What the server has on file may have changed (a login in its terminal).
    if (conn.connected) unawaited(conn.accounts.refresh(check: true).catchError((_) {}));
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    await guard(context, action);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _rename(ClaudeAccount a) async {
    final label = await promptText(
      context,
      title: '계정 이름',
      initial: a.label,
      hint: a.email.isEmpty ? '회사, 개인 …' : '비우면 ${a.email}',
    );
    if (label != null && mounted) await _run(() => conn.accounts.rename(a.id, label.trim()));
  }

  Future<void> _remove(ClaudeAccount a) async {
    final sessions = conn.sessions.values.where((s) => s.account == a.id).length;
    final to = conn.accounts.defaultId == a.id ? ClaudeAccount.main : conn.accounts.defaultId;
    final ok = await confirmAction(
      context,
      title: '${a.name} 계정을 제거할까요?',
      body: [
        '서버에서 이 계정을 로그아웃하고 로그인 정보를 지웁니다. 다시 쓰려면 새로 로그인해야 합니다.',
        if (sessions > 0)
          '이 계정을 쓰던 세션 $sessions개와 대화는 그대로 남고, 다음부터 ${conn.accounts.byId(to)?.name ?? '서버 기본 계정'} 계정으로 실행됩니다.',
        '이 계정에만 따로 해 둔 MCP 서버 로그인과 끝난 백그라운드 세션 목록도 지워집니다.',
      ].join('\n\n'),
      confirm: '제거',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _run(() async {
      final revoked = await conn.accounts.remove(a.id);
      if (!revoked && mounted) {
        showToast(context, '서버에서 지웠지만 Anthropic이 로그아웃을 확인해 주지 않았습니다. claude.ai의 설정 → Claude Code에서 이 로그인을 직접 해제하세요.');
      }
    });
  }

  /// Turns [a] off after saying what that does, or on again.
  Future<void> _toggle(ClaudeAccount a) async {
    if (!a.disabled) {
      final accounts = conn.accounts;
      final others = [for (final o in accounts.enabled) if (o.id != a.id) o];
      final next = others.where((o) => o.state != AccountState.signedOut).firstOrNull ?? others.firstOrNull;
      final running = conn.sessions.values.where((s) => s.claude && s.running && (s.account ?? ClaudeAccount.main) == a.id).length;
      final isDefault = accounts.defaultId == a.id;
      if (isDefault || running > 0) {
        final ok = await confirmAction(
          context,
          title: '${a.name} 계정을 사용 안 함으로 바꿀까요?',
          body: [
            '이 앱에서 보이지 않고 새 세션에도 쓰이지 않습니다. 서버의 로그인은 그대로이고, 언제든 다시 사용으로 바꿀 수 있습니다.',
            if (isDefault && next != null) '새 세션의 기본 계정은 ${next.name} 계정으로 바뀝니다.',
            if (running > 0)
              '이 계정으로 실행 중인 세션 $running개는 끝날 때까지 그대로 돌고, 다시 시작할 때 기본 계정으로 실행됩니다.',
          ].join('\n\n'),
          confirm: '사용 안 함',
        );
        if (!ok || !mounted) return;
      }
    }
    await _run(() => conn.accounts.setDisabled(a.id, !a.disabled));
  }

  Future<void> _menu(BuildContext bc, ClaudeAccount a) async {
    final canOff = conn.info?.accountsDisable ?? false;
    final picked = await showAppMenu<String>(bc, [
      if (a.disabled) ...[
        menuItem('toggle', '다시 사용'),
        menuItem('rename', '이름 바꾸기'),
        if (!a.isMain) ...[const PopupMenuDivider(), menuItem('remove', '제거')],
      ] else ...[
        if (a.id != conn.accounts.defaultId) menuItem('default', '새 세션에 사용', enabled: a.state != AccountState.signedOut),
        menuItem('rename', '이름 바꾸기'),
        if (conn.canBadgeAccounts) menuItem('badge', '아이콘 표시…'),
        menuItem('login', '다시 로그인'),
        if (canOff) menuItem('toggle', '사용 안 함', enabled: conn.accounts.enabled.length > 1),
        if (!a.isMain) ...[const PopupMenuDivider(), menuItem('remove', '제거')],
      ],
    ]);
    if (picked == null || !mounted) return;
    switch (picked) {
      case 'default':
        await _run(() => conn.accounts.setDefault(a.id));
      case 'toggle':
        await _toggle(a);
      case 'rename':
        await _rename(a);
      case 'badge':
        final chosen = await chooseAccountBadge(context, a, colors: conn.canColorBadges);
        if (chosen != null && (chosen.badge != a.badge || chosen.color != a.badgeColor) && mounted) {
          final color = chosen.color == a.badgeColor ? null : chosen.color;
          await _run(() => conn.accounts.setBadge(a.id, chosen.badge, color: color));
        }
      case 'login':
        await showAccountLogin(context, conn, account: a);
      case 'remove':
        await _remove(a);
    }
  }

  Widget _tile(BuildContext context, ClaudeAccount a, {int? drag}) {
    final p = Palette.of(context);
    final isDefault = a.id == conn.accounts.defaultId;
    final mine = conn.sessions.values.where((s) => s.claude && (s.account ?? ClaudeAccount.main) == a.id);
    final running = mine.where((s) => s.running).length;
    final detail = accountDetail(a);
    if (a.disabled) {
      return Opacity(
        opacity: 0.55,
        child: ListTile(
          leading: const Icon(Icons.block, size: 18),
          title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            [if (detail.isNotEmpty) detail, mine.isEmpty ? '세션 없음' : '세션 ${mine.length}개'].join(' · '),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                onPressed: conn.connected && !_busy ? () => _toggle(a) : null,
                child: const Text('다시 사용'),
              ),
              Builder(
                builder: (bc) => IconBtn(
                  icon: Icons.more_horiz,
                  tooltip: '${a.name} 더보기',
                  onPressed: conn.connected && !_busy ? () => _menu(bc, a) : null,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return ListTile(
      leading: Icon(
        isDefault ? Icons.radio_button_checked : Icons.radio_button_off,
        size: 18,
        color: isDefault ? p.accent : null,
      ),
      title: Row(
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: AgentIcon('claude', size: 16, badge: a.mark, badgeLabel: a.name),
          ),
          Flexible(child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (isDefault) ...[const SizedBox(width: 8), Pill('새 세션', color: p.accent)],
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (detail.isNotEmpty) Text(detail),
          if (a.state == AccountState.signedOut)
            Text('로그인이 필요합니다', style: TextStyle(color: p.red))
          else if (a.state == AccountState.unknown)
            const Text('로그인 상태를 확인하지 못했습니다'),
          Text(
            [
              mine.isEmpty ? '세션 없음' : '세션 ${mine.length}개${running > 0 ? ' ($running개 실행 중)' : ''}',
              for (final w in a.usage) '${windowLabel(w.minutes)} ${w.usedPercent.round()}%',
            ].join(' · '),
          ),
        ],
      ),
      onTap: !conn.connected || _busy || isDefault || a.state == AccountState.signedOut
          ? null
          : () => _run(() => conn.accounts.setDefault(a.id)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (drag != null) DragHandle(index: drag, name: a.name),
          if (a.state == AccountState.signedOut)
            TextButton(
              onPressed: conn.connected && !_busy ? () => showAccountLogin(context, conn, account: a) : null,
              child: Text(_busy ? '로그인 중…' : '로그인'),
            ),
          Builder(
            builder: (bc) => IconBtn(
              icon: Icons.more_horiz,
              tooltip: '${a.name} 더보기',
              onPressed: conn.connected && !_busy ? () => _menu(bc, a) : null,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: conn,
      builder: (context, _) {
        final accounts = conn.accounts;
        final login = accounts.login;
        final problem = conn.info?.accountsProblem;
        final off = [for (final a in accounts.list) if (a.disabled) a];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(padding: EdgeInsets.fromLTRB(4, 20, 4, 8), child: SectionLabel('Claude 계정')),
            Material(
              color: p.panel,
              shape: RoundedRectangleBorder(
                side: BorderSide(color: p.border),
                borderRadius: BorderRadius.circular(10),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ReorderList(
                    ids: [for (final a in accounts.enabled) a.id],
                    onOrder: conn.setAccountOrder,
                    itemBuilder: (context, i) => _tile(
                      context,
                      accounts.enabled[i],
                      drag: accounts.enabled.length > 1 ? i : null,
                    ),
                  ),
                  if (login != null && login.expires.isAfter(DateTime.now()))
                    ListTile(
                      leading: const Icon(Icons.hourglass_empty, size: 18),
                      title: const Text('진행 중인 로그인'),
                      subtitle: const Text('로그인 페이지에서 받은 코드를 넣으면 끝납니다'),
                      enabled: conn.connected,
                      onTap: () => showAccountLogin(context, conn, resume: login),
                    ),
                  ListTile(
                    leading: const Icon(Icons.add, size: 18),
                    title: const Text('계정 추가'),
                    subtitle: problem == null ? null : Text(problem),
                    enabled: conn.connected && problem == null && !_busy,
                    onTap: () => showAccountLogin(context, conn),
                  ),
                  if (off.isNotEmpty) ...[
                    ListTile(
                      leading: Icon(_showOff ? Icons.expand_less : Icons.expand_more, size: 18),
                      title: Text('사용 안 함 ${off.length}개'),
                      onTap: () => setState(() => _showOff = !_showOff),
                    ),
                    if (_showOff) for (final a in off) _tile(context, a),
                  ],
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '고른 계정은 새로 만드는 세션에 쓰입니다. 이미 있는 세션은 쓰던 계정 그대로이고, 세션 메뉴의 "Claude 계정"에서 따로 바꿉니다. '
                '사용 한도에 닿아도 계정을 자동으로 바꾸지 않습니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Opens the login of a new account, of [account] again, or [resume], one
/// under way.
Future<void> showAccountLogin(BuildContext context, ServerConn conn, {ClaudeAccount? account, AccountLogin? resume}) =>
    showPanel<void>(context, AccountLoginPanel(conn: conn, account: account, resume: resume), width: 520, height: 560);

/// The login of an account, in steps: the page, the code it shows, done.
class AccountLoginPanel extends StatefulWidget {
  const AccountLoginPanel({super.key, required this.conn, this.account, this.resume, this.open});
  final ServerConn conn;
  final ClaudeAccount? account;
  final AccountLogin? resume;

  /// Opens the login page (a test's own).
  final Future<void> Function(Uri url)? open;

  @override
  State<AccountLoginPanel> createState() => _AccountLoginPanelState();
}

class _AccountLoginPanelState extends State<AccountLoginPanel> {
  final _label = TextEditingController(), _code = TextEditingController();
  late AccountLogin? _login = widget.resume;
  late final ClaudeAccount? _again = widget.account ?? _resumed;
  ClaudeAccount? _done;
  bool _busy = false;
  String? _error;

  ServerConn get conn => widget.conn;
  ClaudeAccount? get _resumed => widget.resume?.account == null ? null : conn.accounts.byId(widget.resume!.account);

  @override
  void dispose() {
    _label.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      _error = e.toString();
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _open() async {
    final url = Uri.parse(_login!.url);
    final open = widget.open;
    if (open != null) return open(url);
    if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
      throw Exception('브라우저를 열지 못했습니다. 링크를 복사해 직접 여세요.');
    }
  }

  Future<void> _start() => _run(() async {
    _code.clear();
    final l = await conn.accounts.startLogin(account: _again?.id, label: _label.text.trim());
    if (!mounted) return;
    setState(() => _login = l);
    await _open();
  });

  Future<void> _finish() => _run(() async {
    final login = _login!;
    try {
      _done = await conn.accounts.finishLogin(login.id, _code.text);
    } finally {
      // Whatever went wrong, a login the server no longer has is over.
      if (_done == null) {
        await conn.accounts.refresh().catchError((_) {});
        if (conn.connected && conn.accounts.login?.id != login.id) _login = null;
      }
    }
  });

  Future<void> _cancel() async {
    final login = _login;
    if (login != null) unawaited(conn.accounts.cancelLogin(login.id).catchError((_) {}));
    Navigator.pop(context);
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (text.isNotEmpty && mounted) setState(() => _code.text = text);
  }

  List<Widget> _intro(BuildContext context) => [
    Text(
      _again != null
          ? '${_again.name} 계정에 다시 로그인합니다. 성공하면 이 계정을 쓰는 세션이 새 로그인을 이어서 씁니다.'
          : '추가할 Claude 계정으로 로그인합니다. 로그인 페이지는 이 기기의 브라우저에서 열리고, 로그인 정보는 서버에만 저장됩니다.',
    ),
    const SizedBox(height: 16),
    if (_again == null) ...[
      TextField(
        controller: _label,
        maxLength: 60,
        decoration: const InputDecoration(labelText: '계정 이름 (선택)', hintText: '회사, 개인 …', counterText: ''),
        onSubmitted: (_) => _start(),
      ),
      const SizedBox(height: 16),
    ],
    Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        onPressed: _busy || !conn.connected ? null : _start,
        icon: _busy ? const Spinner(size: 16) : const Icon(Icons.open_in_new, size: 16),
        label: const Text('로그인 페이지 열기'),
      ),
    ),
  ];

  List<Widget> _waiting(BuildContext context, AccountLogin login) {
    final p = Palette.of(context);
    return [
      const Text('1. 브라우저에서 로그인하고 승인합니다.'),
      const SizedBox(height: 4),
      Text(
        _again == null
            ? '브라우저가 다른 Claude 계정에 로그인되어 있다면 그 계정이 추가됩니다. 페이지에서 먼저 계정을 바꾸세요.'
            : '${_again.email.isEmpty ? '같은 계정' : _again.email}으로 로그인하세요. 다른 계정으로 로그인하면 이 자리가 그 계정으로 바뀝니다.',
        style: TextStyle(fontSize: 12, color: p.muted),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: _busy ? null : () => _run(_open),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('다시 열기'),
          ),
          OutlinedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: login.url));
              if (context.mounted) showToast(context, '로그인 링크를 복사했습니다');
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('링크 복사'),
          ),
        ],
      ),
      const SizedBox(height: 20),
      const Text('2. 페이지에 나온 코드를 붙여 넣습니다.'),
      const SizedBox(height: 8),
      TextField(
        controller: _code,
        autocorrect: false,
        enableSuggestions: false,
        style: mono(context),
        decoration: InputDecoration(
          labelText: '로그인 코드',
          suffixIcon: IconBtn(icon: Icons.content_paste, tooltip: '붙여넣기', onPressed: _paste),
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _code.text.trim().isEmpty ? null : _finish(),
      ),
      const SizedBox(height: 16),
      Row(
        children: [
          FilledButton(
            onPressed: _busy || !conn.connected || _code.text.trim().isEmpty ? null : _finish,
            child: const Text('로그인'),
          ),
          const SizedBox(width: 8),
          TextButton(onPressed: _busy ? null : _cancel, child: const Text('취소')),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '${TimeOfDay.fromDateTime(login.expires).format(context)}까지 마쳐야 합니다. 앱을 닫아도 설정 → Claude 계정에서 이어서 할 수 있습니다.',
        style: TextStyle(fontSize: 12, color: p.muted),
      ),
    ];
  }

  List<Widget> _finished(BuildContext context, ClaudeAccount a) {
    final p = Palette.of(context);
    final changed = _again != null && _again.email.isNotEmpty && a.email != _again.email;
    final isDefault = conn.accounts.defaultId == a.id;
    return [
      Row(
        children: [
          Icon(Icons.check_circle_outline, size: 18, color: p.green),
          const SizedBox(width: 8),
          Expanded(child: Text(_again == null ? '${a.name} 계정을 추가했습니다' : '${a.name} 계정에 다시 로그인했습니다')),
        ],
      ),
      const SizedBox(height: 6),
      Text(accountDetail(a), style: TextStyle(fontSize: 12, color: p.muted)),
      if (changed) ...[
        const SizedBox(height: 8),
        Text('전에는 ${_again.email}이었습니다. 지금은 ${a.email}로 실행됩니다.', style: TextStyle(color: p.amber)),
      ],
      const SizedBox(height: 16),
      Row(
        children: [
          if (!isDefault) ...[
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                      await conn.accounts.setDefault(a.id);
                      if (context.mounted) Navigator.pop(context);
                    }),
              child: const Text('새 세션에 사용'),
            ),
            const SizedBox(width: 8),
          ],
          TextButton(onPressed: () => Navigator.pop(context), child: Text(isDefault ? '닫기' : '나중에')),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final login = _login, done = _done;
    return Scaffold(
      appBar: PanelHeader(title: _again == null ? 'Claude 계정 추가' : 'Claude 계정 다시 로그인'),
      body: ListenableBuilder(
        listenable: conn,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          children: [
            ...done != null
                ? _finished(context, done)
                : login != null
                ? _waiting(context, login)
                : _intro(context),
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 16),
                child: Align(alignment: Alignment.centerLeft, child: Spinner(size: 16)),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(_error!, style: TextStyle(color: p.red)),
              ),
          ],
        ),
      ),
    );
  }
}

/// Picks the account session [info] runs on. One that runs has to start
/// again for it, which is asked first.
Future<void> pickSessionAccount(BuildContext context, ServerConn conn, SessionInfo info) async {
  final now = info.account ?? ClaudeAccount.main;
  final picked = await showAppDialog<String>(
    context: context,
    builder: (context) => ChoiceDialog(
      title: '이 세션의 Claude 계정',
      children: [
        for (final a in conn.accounts.enabled)
          ChoiceRow(
            title: a.name,
            subtitle: a.state == AccountState.signedOut ? '로그인이 필요합니다' : accountDetail(a),
            leading: AgentIcon('claude', size: 16, badge: a.mark, badgeLabel: a.name),
            current: a.id == now,
            autofocus: a.id == now,
            onTap: a.id == now || a.state != AccountState.signedOut ? () => Navigator.pop(context, a.id) : null,
          ),
      ],
    ),
  );
  if (picked == null || picked == now || !context.mounted) return;
  // As it is now: it may have started or stopped meanwhile.
  final running = (conn.sessions[info.id] ?? info).running;
  if (running) {
    final ok = await confirmAction(
      context,
      title: '세션을 다시 시작해 계정을 바꿀까요?',
      body:
          'Claude를 멈추고 ${conn.accounts.byId(picked)?.name ?? ''} 계정으로 같은 대화를 이어서 다시 시작합니다. '
          '일하는 중이거나 백그라운드 작업이 있으면 바꾸지 않습니다. 다른 세션에는 영향이 없습니다.'
          '${info.docker ? '\n\n이 세션의 Docker 컨테이너를 새로 만들므로, 컨테이너 안에만 설치한 것은 사라집니다.' : ''}',
      confirm: '다시 시작',
    );
    if (!ok || !context.mounted) return;
  }
  await guard(context, () => conn.setSessionAccount(info.id, picked, restart: running));
}

/// The account a session not started yet will run on, to change it.
class AccountChoice extends StatelessWidget {
  const AccountChoice({super.key, required this.conn, required this.info, this.onPressed});
  final ServerConn conn;
  final SessionInfo info;

  /// In place of the plain account chooser.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: conn.connected ? onPressed ?? () => pickSessionAccount(context, conn, info) : null,
    icon: const Icon(Icons.person_outline, size: 16),
    label: Text('${conn.accounts.nameOf(info.account)} 계정', maxLines: 1, overflow: TextOverflow.ellipsis),
  );
}

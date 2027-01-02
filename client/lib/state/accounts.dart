import '../core/accounts.dart';
import '../core/models.dart';
import '../core/order.dart';

/// What a connection knows of the server's Claude accounts. Empty for a
/// guest, and with a server from before there were several.
class Accounts {
  Accounts({required this._call, required this._changed, List<String> Function()? order, bool Function()? usageAuto})
    : _order = order ?? (() => const []),
      _usageAuto = usageAuto ?? (() => true);

  final Future<dynamic> Function(String method, [Object? params]) _call;
  final void Function() _changed;
  final List<String> Function() _order;

  /// Whether the server asks for the usage on its own.
  final bool Function() _usageAuto;

  List<ClaudeAccount> list = [];

  /// The account new sessions run on.
  String defaultId = ClaudeAccount.main;
  AccountLogin? login;

  /// The ones not turned off, in this device's order: what the app shows and
  /// offers.
  List<ClaudeAccount> get enabled => orderedBy(list.where((a) => !a.disabled), _order(), (a) => a.id);

  /// More than one in use: worth telling apart in the sessions.
  bool get several => enabled.length > 1;

  /// Whether a session on [id] shows its account: there are several, or it
  /// is still on one that was turned off.
  bool showsAccount(String? id) => several || (byId(id)?.disabled ?? false);

  /// The account with [id], as a session has it (null: the server's own).
  ClaudeAccount? byId(String? id) => list.where((a) => a.id == (id ?? ClaudeAccount.main)).firstOrNull;

  /// What [id] is called in a session; null when there is nothing to tell.
  String? nameOf(String? id) => showsAccount(id) ? byId(id)?.name ?? '제거된 계정' : null;

  /// The badge to draw on the icon of a session on account [id] (null: the
  /// server's own): none unless there are several accounts and it has one.
  String? badgeOf(String? id) {
    final b = several ? byId(id)?.mark : null;
    return b == null || b.isEmpty ? null : b;
  }

  void apply(Object? data) {
    if (data is! Map<String, dynamic>) return;
    list = [for (final a in data['accounts'] as List? ?? const []) ClaudeAccount.fromJson(a as Map<String, dynamic>)];
    defaultId = data['default'] as String? ?? ClaudeAccount.main;
    login = data['login'] is Map ? AccountLogin.fromJson(data['login'] as Map<String, dynamic>) : null;
    _changed();
  }

  void clear() {
    list = [];
    login = null;
  }

  Future<void> refresh({bool check = false}) async => apply(await _call('account.list', {if (check) 'refresh': true}));

  /// Starts a login: of a new account called [label], or of [account] again.
  Future<AccountLogin> startLogin({String? account, String label = ''}) async {
    final l = AccountLogin.fromJson(
      await _call('account.login', {'account': ?account, if (label.isNotEmpty) 'label': label}) as Map<String, dynamic>,
    );
    login = l;
    _changed();
    return l;
  }

  Future<ClaudeAccount> finishLogin(String id, String code) async {
    final a = ClaudeAccount.fromJson(
      await _call('account.loginCode', {'id': id, 'code': code.trim()}) as Map<String, dynamic>,
    );
    login = null;
    await refresh();
    return a;
  }

  Future<void> cancelLogin(String id) async {
    await _call('account.loginCancel', {'id': id});
    if (login?.id == id) login = null;
    _changed();
  }

  Future<void> rename(String id, String label) async {
    await _call('account.rename', {'id': id, 'label': label});
    await refresh();
  }

  /// Marks an account with [badge] ('' for none).
  Future<void> setBadge(String id, String badge, {String? color}) async {
    await _call('account.setBadge', {'id': id, 'badge': badge, 'color': ?color});
    await refresh();
  }

  Future<void> setDefault(String id) async => apply(await _call('account.setDefault', {'id': id}));

  /// Turns an account off, or on again.
  Future<void> setDisabled(String id, bool disabled) async =>
      apply(await _call('account.setDisabled', {'id': id, 'disabled': disabled}));

  /// Removes an account; false when Anthropic did not confirm that its
  /// login has ended.
  Future<bool> remove(String id) async {
    final r = await _call('account.remove', {'id': id});
    await refresh();
    return r is Map && r['revoked'] == true;
  }

  /// Why [a] has no figures, in a few words; null when it has some.
  String? noteOf(ClaudeAccount a) => a.usage.isNotEmpty
      ? null
      : a.state == AccountState.signedOut
      ? '로그인 필요'
      : a.authMethod.isNotEmpty
      ? 'API 키 사용 중'
      : a.usageError.isNotEmpty
      ? '가져오지 못함'
      : _usageAuto()
      ? '불러오는 중'
      : '자동 조회 꺼짐';

  /// [usage] with Claude Code's split by account, once there are several:
  /// the server's own list has only the default account's. Each account has
  /// its row, with a note instead of figures when it has none yet; the ones
  /// turned off have none. With one account its row stays where Claude's was.
  List<AgentUsage> split(List<AgentUsage> usage) {
    final accounts = enabled;
    if (accounts.isEmpty) return usage;
    if (!several) {
      final a = accounts.first;
      final own = usage.where((u) => u.agent == 'claude').firstOrNull;
      final windows = own != null && own.windows.isNotEmpty ? own.windows : a.usage;
      final row = AgentUsage(
        agent: 'claude',
        plan: own?.plan ?? (a.plan.isEmpty ? null : a.plan),
        windows: windows,
        updatedAt: own?.updatedAt ?? a.usageAt,
        error: own?.error ?? (a.usageError.isEmpty ? null : a.usageError),
        note: windows.isEmpty ? noteOf(a) : null,
      );
      return [if (own == null) row, for (final u in usage) u.agent == 'claude' ? row : u];
    }
    return [
      for (final a in accounts)
        AgentUsage(
          agent: 'claude',
          plan: a.plan,
          windows: a.usage,
          updatedAt: a.usageAt,
          error: a.usageError.isEmpty ? null : a.usageError,
          note: noteOf(a),
          account: a,
        ),
      for (final u in usage)
        if (u.agent != 'claude') u,
    ];
  }
}

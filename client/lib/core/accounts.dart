// The Claude accounts of a server (account.*): the logins its Claude Code
// sessions can run on. Tokens stay on the server.
import 'models.dart';

/// Whether an account's login can be used.
enum AccountState { ok, signedOut, unknown }

/// A badge and its background color in one string, which is what the icons
/// take. The server refuses line breaks in a badge, so one parts them.
String badgeMark(String badge, String color) => badge.isEmpty || color.isEmpty ? badge : '$badge\n$color';

/// One Claude login on the server.
class ClaudeAccount {
  ClaudeAccount({
    required this.id,
    this.label = '',
    this.badge = '',
    this.badgeColor = '',
    this.email = '',
    this.org = '',
    this.plan = '',
    this.state = AccountState.unknown,
    this.authMethod = '',
    this.expiresAt,
    this.usage = const [],
    this.usageAt,
    this.disabled = false,
    this.usageError = '',
  });

  /// The server's own login, the one a claude in its terminal uses too.
  static const main = 'main';

  final String id;

  /// What the owner calls it; empty: shown by its email.
  final String label;

  /// What marks it on its icon: '', text, or `icon:name` (account_badge.dart).
  final String badge;

  /// The badge's background, `#rrggbb`; '': the theme's accent.
  final String badgeColor;

  /// The badge as AgentIcon draws it, with its color.
  String get mark => badgeMark(badge, badgeColor);
  final String email, org, plan;
  final AccountState state;

  /// Set when something else than a claude.ai login is in use (an API key).
  final String authMethod;

  /// When it has to be logged in again, if known.
  final DateTime? expiresAt;

  /// Its limits, as its sessions last reported them.
  final List<UsageWindow> usage;
  final DateTime? usageAt;

  /// Turned off in the app: not used, not shown, its login as it was.
  final bool disabled;

  /// Why the last try to fetch its limits failed; older figures may remain.
  final String usageError;

  bool get isMain => id == main;

  String get name => label.isNotEmpty
      ? label
      : email.isNotEmpty
      ? email
      : isMain
      ? '서버 기본 계정'
      : '이름 없는 계정';

  factory ClaudeAccount.fromJson(Map<String, dynamic> j) => ClaudeAccount(
    id: j['id'] as String,
    label: j['label'] as String? ?? '',
    badge: j['badge'] as String? ?? '',
    badgeColor: j['badgeColor'] as String? ?? '',
    email: j['email'] as String? ?? '',
    org: j['org'] as String? ?? '',
    plan: j['plan'] as String? ?? '',
    state: switch (j['state']) {
      'ok' => AccountState.ok,
      'signedOut' => AccountState.signedOut,
      _ => AccountState.unknown,
    },
    authMethod: j['authMethod'] as String? ?? '',
    expiresAt: DateTime.tryParse(j['expiresAt'] as String? ?? '')?.toLocal(),
    usage: [for (final w in j['usage'] as List? ?? const []) UsageWindow.fromJson(w as Map<String, dynamic>)],
    usageAt: DateTime.tryParse(j['usageAt'] as String? ?? '')?.toLocal(),
    disabled: j['disabled'] as bool? ?? false,
    usageError: j['usageError'] as String? ?? '',
  );
}

/// A login under way: its page is opened in a browser, and the code it
/// shows goes back to the server.
class AccountLogin {
  AccountLogin({required this.id, required this.url, this.account, required this.expires});
  final String id, url;

  /// The account being logged in again; null: a new one.
  final String? account;
  final DateTime expires;

  factory AccountLogin.fromJson(Map<String, dynamic> j) => AccountLogin(
    id: j['id'] as String,
    url: j['url'] as String,
    account: (j['account'] as String?)?.isEmpty ?? true ? null : j['account'] as String,
    expires: DateTime.tryParse(j['expires'] as String? ?? '')?.toLocal() ?? DateTime.now(),
  );
}

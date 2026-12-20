// Which usage rows the usage view has: all there are to show, and the ones
// this device has not left out.
import '../core/accounts.dart';
import '../core/models.dart';
import '../core/order.dart';
import 'server_conn.dart';

extension UsageRows on ServerConn {
  /// What a row is called in the choice of what to show: stable across a
  /// server having one Claude account or several (its key is not), and a
  /// new account is not in it until it is left out.
  String usageId(AgentUsage u) => switch (usageAccount(u)) {
    final account? => '${u.agent}@$account',
    null => u.agent,
  };

  /// The Claude account a row is of, also where the only one in use is not
  /// named in it; null for the other agents.
  String? usageAccount(AgentUsage u) =>
      u.agent == 'claude' ? u.account?.id ?? accounts.enabled.firstOrNull?.id ?? ClaudeAccount.main : null;

  /// The rows the usage view could show, in its order: every Claude account,
  /// even before it has figures, and the other agents that have some. Empty
  /// for a guest. An account turned off is not among them, nor is an agent
  /// hidden on this device, nor Claude Code with no figures where it is not
  /// installed. Agents and accounts follow this device's order.
  List<AgentUsage> usageCandidates() {
    if (isGuest) return const [];
    final rows = [
      for (final u in accounts.split(usage))
        if (!agentHidden(u.agent) && (u.windows.isNotEmpty || (u.note != null && (agentById(u.agent)?.installed ?? true))))
          u,
    ];
    // An agent's accounts stay in their own order.
    final order = orderedBy(
      {for (final a in agents) a.id, for (final u in rows) u.agent},
      profile.agentOrder,
      (id) => id,
    );
    return [
      for (final id in order)
        for (final u in rows)
          if (u.agent == id) u,
    ];
  }

  bool usageHidden(AgentUsage u) => profile.hiddenUsage.contains(usageId(u));

  /// The rows the usage view shows: the candidates not left out.
  List<AgentUsage> shownUsage() => [
    for (final u in usageCandidates())
      if (!usageHidden(u)) u,
  ];
}

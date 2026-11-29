// The agents' subscription usage, at the foot of the sidebar.
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'agent_icon.dart';
import 'theme.dart';

/// "5h", "wk", or the window's length.
String windowLabel(int minutes) => switch (minutes) {
  300 => '5시간',
  10080 => '주간',
  60 => '1시간',
  43200 => '월간',
  _ when minutes % 1440 == 0 => '${minutes ~/ 1440}일',
  _ when minutes % 60 == 0 => '${minutes ~/ 60}시간',
  _ => '$minutes분',
};

/// Time until [t]: "3시간 54분", "6일 7시간", "곧".
String untilLabel(DateTime t, {DateTime? now}) {
  final d = t.difference(now ?? DateTime.now());
  if (d.inMinutes <= 0) return '곧';
  if (d.inDays > 0) return '${d.inDays}일 ${d.inHours % 24}시간';
  if (d.inHours > 0) return '${d.inHours}시간 ${d.inMinutes % 60}분';
  return '${d.inMinutes}분';
}

/// The usage of each agent the server has: a line each, a bar per limit.
class UsageFooter extends StatelessWidget {
  const UsageFooter({super.key, required this.conn});
  final ServerConn conn;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final rows = [
      for (final u in conn.usage)
        if (u.windows.isNotEmpty) u,
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [for (final u in rows) _UsageRow(u, name: conn.agentById(u.agent)?.name ?? u.agent)],
      ),
    );
  }
}

class _UsageRow extends StatelessWidget {
  const _UsageRow(this.u, {required this.name});
  final AgentUsage u;
  final String name;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final tip = [
      '$name${u.plan == null || u.plan!.isEmpty ? '' : ' · ${u.plan}'}',
      for (final w in u.windows)
        '${windowLabel(w.minutes)} ${w.usedPercent.round()}% 사용'
            '${w.resetsAt == null ? '' : ' · ${untilLabel(w.resetsAt!)} 뒤 초기화'}',
    ].join('\n');
    return Tooltip(
      message: tip,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            AgentIcon(u.agent, size: 13),
            const SizedBox(width: 8),
            for (final w in u.windows) ...[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${windowLabel(w.minutes)} ${w.usedPercent.round()}%',
                      style: TextStyle(fontSize: 11, color: p.muted),
                    ),
                    const SizedBox(height: 2),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        value: w.usedPercent / 100,
                        minHeight: 3,
                        backgroundColor: p.border,
                        color: w.usedPercent >= 90
                            ? p.red
                            : w.usedPercent >= 70
                            ? p.amber
                            : p.accent,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
            ],
          ],
        ),
      ),
    );
  }
}

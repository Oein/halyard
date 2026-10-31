// The session's /goal: the condition Claude keeps working toward, and how
// the checks after each turn have gone.
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/session_controller.dart';
import 'agents.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

void showGoal(BuildContext context, SessionController ctl) => showPanel<void>(
  context,
  Scaffold(
    appBar: const PanelHeader(title: '목표'),
    body: ListenableBuilder(
      listenable: ctl,
      builder: (context, _) {
        final g = Goal.latest(ctl.events);
        if (g == null) return const EmptyState(icon: Icons.flag_outlined, title: '설정한 목표가 없습니다');
        return ListView(padding: const EdgeInsets.all(16), children: [GoalCard(g)]);
      },
    ),
  ),
  width: 520,
  height: 420,
);

class GoalCard extends StatelessWidget {
  const GoalCard(this.goal, {super.key});
  final Goal goal;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final g = goal;
    final (color, icon, label) = switch (g.status) {
      'met' => (p.green, Icons.flag, '달성'),
      'failed' => (p.red, Icons.error_outline, '이룰 수 없음'),
      'cleared' => (p.muted, Icons.outlined_flag, '해제됨'),
      _ => (p.accent, Icons.flag_outlined, g.checks == 0 ? '진행 중' : '진행 중 · 확인 ${g.checks}회'),
    };
    final start = g.setAt;
    final end = g.active ? DateTime.now() : g.endedAt;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: g.active ? p.accentSoft : p.panel2,
        border: Border.all(color: g.active ? p.accentLine : p.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  [label, if (start != null && end != null) elapsed(end.difference(start))].join(' · '),
                  style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SelectableText(g.condition, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
          if (g.reason != null) ...[
            const SizedBox(height: 6),
            Text(g.status == 'checked' ? '마지막 확인' : '판단', style: TextStyle(fontSize: 11, color: p.muted)),
            SelectableText(g.reason!, style: TextStyle(fontSize: 12, color: p.muted)),
          ],
        ],
      ),
    );
  }
}

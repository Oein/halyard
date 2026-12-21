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
        final g = Goal.latest(ctl.goalEvents);
        if (g == null) return const EmptyState(icon: Icons.flag_outlined, title: '설정한 목표가 없습니다');
        return ListView(padding: const EdgeInsets.all(16), children: [GoalCard(g, clamp: false)]);
      },
    ),
  ),
  width: 520,
  height: 420,
);

class GoalCard extends StatelessWidget {
  const GoalCard(this.goal, {super.key, this.clamp = true});
  final Goal goal;

  /// Long text folds to a few lines (in the inspector); the goal's own
  /// panel shows it all.
  final bool clamp;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final g = goal;
    final (color, icon, label) = switch (g.status) {
      'met' => (p.green, Icons.flag, '달성'),
      'failed' => (p.red, Icons.error_outline, '이룰 수 없음'),
      'paused' => (p.muted, Icons.pause_circle_outline, '일시 중지'),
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
          if (clamp)
            ClampedText(g.condition, maxLines: 6, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500))
          else
            SelectableText(g.condition, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
          if (g.reason != null) ...[
            const SizedBox(height: 6),
            Text(switch (g.status) {
              'checked' => '마지막 확인',
              'paused' => '사유',
              _ => '판단',
            }, style: TextStyle(fontSize: 11, color: p.muted)),
            if (clamp)
              ClampedText(g.reason!, maxLines: 4, style: TextStyle(fontSize: 12, color: p.muted))
            else
              SelectableText(g.reason!, style: TextStyle(fontSize: 12, color: p.muted)),
          ],
        ],
      ),
    );
  }
}

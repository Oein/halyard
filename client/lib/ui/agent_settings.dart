// The settings page of the coding agents: their order and which of them new
// sessions are offered.
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'agent_icon.dart';
import 'reorder_list.dart';
import 'theme.dart';
import 'widgets.dart';

class AgentSettings extends StatefulWidget {
  const AgentSettings({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<AgentSettings> createState() => _AgentSettingsState();
}

class _AgentSettingsState extends State<AgentSettings> {
  /// Whether the agents not installed are listed.
  bool _showMissing = false;

  ServerConn get conn => widget.conn;

  Widget _card(Palette p, List<Widget> children) => Material(
    color: p.panel,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: p.border),
      borderRadius: BorderRadius.circular(10),
    ),
    clipBehavior: Clip.antiAlias,
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
  );

  Widget _tile(CodingAgent a, int i, {required bool last, required bool several}) {
    final hidden = conn.agentHidden(a.id);
    return ListTile(
      leading: Opacity(opacity: hidden ? 0.4 : 1, child: AgentIcon(a.id, size: 18)),
      title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(a.chat ? '채팅으로 봅니다' : '터미널로 봅니다'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // The last one offered cannot be hidden.
          Switch(value: !hidden, onChanged: last && !hidden ? null : (on) => conn.setAgentHidden(a.id, !on)),
          if (several) DragHandle(index: i, name: a.name),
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
        final installed = conn.orderedAgents;
        final missing = [
          for (final a in conn.agents)
            if (!a.installed) a,
        ];
        final shown = installed.where((a) => !conn.agentHidden(a.id)).length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(padding: EdgeInsets.fromLTRB(4, 20, 4, 8), child: SectionLabel('에이전트')),
            _card(p, [
              if (installed.isEmpty) const ListTile(title: Text('서버에 설치된 에이전트가 없습니다')),
              ReorderList(
                ids: [for (final a in installed) a.id],
                onOrder: conn.setAgentOrder,
                itemBuilder: (context, i) =>
                    _tile(installed[i], i, last: shown <= 1, several: installed.length > 1),
              ),
            ]),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '여기 순서대로 새 세션의 에이전트 선택과 사용량에 보입니다. 끈 에이전트는 두 곳에서 빠지고, 이미 있는 세션은 그대로입니다. '
                '이 기기에만 적용됩니다.',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
            if (missing.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: _card(p, [
                  ListTile(
                    leading: Icon(_showMissing ? Icons.expand_less : Icons.expand_more, size: 18),
                    title: Text('설치 안 됨 ${missing.length}개'),
                    onTap: () => setState(() => _showMissing = !_showMissing),
                  ),
                  if (_showMissing)
                    for (final a in missing)
                      ListTile(
                        leading: Opacity(opacity: 0.4, child: AgentIcon(a.id, size: 18)),
                        title: Text(a.name, style: TextStyle(color: p.muted)),
                      ),
                ]),
              ),
          ],
        );
      },
    );
  }
}

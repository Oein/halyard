import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'agent_icon.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

/// Claude Code sessions and Codex threads recorded in a project, including
/// ones started on the server directly, so they can be continued from the
/// app.
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key, required this.conn, required this.project});
  final ServerConn conn;
  final Project project;

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  late Future<List<HistoryEntry>> _future = widget.conn.history(widget.project.id);

  Future<void> _open(HistoryEntry h) async {
    final r = await guard(
      context,
      () => widget.conn.call('session.import', {
        'projectId': widget.project.id,
        'claudeSessionId': h.claudeSessionId,
        if (h.agent != null) 'agent': h.agent,
      }),
    );
    if (r == null || !mounted) return;
    // A session in the archive comes out of it: sailboat does that on import,
    // and its state update brings it back to the sidebar.
    final s = SessionInfo.fromJson(r as Map<String, dynamic>);
    widget.conn.sessions[s.id] = s;
    Navigator.pop(context, s.id);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PanelHeader(title: '지난 세션 · ${widget.project.name}'),
      body: FutureBuilder(
        future: _future,
        builder: (context, snap) {
          if (snap.hasError) {
            return EmptyState(
              icon: Icons.error_outline,
              title: '기록을 불러오지 못했습니다',
              body: '${snap.error}',
              action: TextButton(
                onPressed: () => setState(() {
                  // Its error is the FutureBuilder's to show, from the next
                  // frame: a quick failure is not left unhandled before it.
                  _future = widget.conn.history(widget.project.id)..ignore();
                }),
                child: const Text('다시 시도'),
              ),
            );
          }
          final list = snap.data;
          if (list == null) return const Center(child: CircularProgressIndicator());
          if (list.isEmpty) {
            return const EmptyState(icon: Icons.history, title: '이 폴더에서 실행한 Claude Code나 Codex 세션이 없습니다');
          }
          return ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(),
            itemBuilder: (context, i) {
              final h = list[i];
              return ListTile(
                leading: AgentIcon(h.agent, size: 18),
                title: Text(
                  h.title.isNotEmpty ? h.title : (h.firstPrompt ?? h.claudeSessionId),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  [ago(h.modifiedAt), if (h.firstPrompt != null && h.title.isNotEmpty) h.firstPrompt!].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: switch (h) {
                  HistoryEntry(archived: true) => Text(
                    '보관됨 · 꺼내기',
                    style: TextStyle(color: Palette.of(context).accent),
                  ),
                  HistoryEntry(known: true) => const Text('앱에 있음 · 열기'),
                  _ => Icon(Icons.chevron_right, size: 16, color: Palette.of(context).muted),
                },
                onTap: () => _open(h),
              );
            },
          );
        },
      ),
    );
  }
}

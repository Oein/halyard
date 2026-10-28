import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'widgets.dart';

/// Claude Code sessions recorded in a project, including ones started on
/// the server directly, so they can be continued from the app.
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
      () => widget.conn.call('session.import', {'projectId': widget.project.id, 'claudeSessionId': h.claudeSessionId}),
    );
    if (r == null || !mounted) return;
    final s = SessionInfo.fromJson(r as Map<String, dynamic>);
    widget.conn.sessions[s.id] = s;
    Navigator.pop(context, s.id);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('History · ${widget.project.name}')),
      body: FutureBuilder(
        future: _future,
        builder: (context, snap) {
          if (snap.hasError) {
            return EmptyState(
              icon: Icons.error_outline,
              title: 'Could not load history',
              body: '${snap.error}',
              action: TextButton(
                onPressed: () => setState(() => _future = widget.conn.history(widget.project.id)),
                child: const Text('Retry'),
              ),
            );
          }
          final list = snap.data;
          if (list == null) return const Center(child: CircularProgressIndicator());
          if (list.isEmpty) {
            return const EmptyState(icon: Icons.history, title: 'No Claude Code sessions in this folder yet');
          }
          return ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(),
            itemBuilder: (context, i) {
              final h = list[i];
              return ListTile(
                title: Text(
                  h.title.isNotEmpty ? h.title : (h.firstPrompt ?? h.claudeSessionId),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  [
                    relativeTime(h.modifiedAt),
                    if (h.firstPrompt != null && h.title.isNotEmpty) h.firstPrompt!,
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: h.known ? const Chip(label: Text('in app')) : const Icon(Icons.chevron_right),
                onTap: () => _open(h),
              );
            },
          );
        },
      ),
    );
  }
}

// Claude Code's background sessions (`claude agents`): listed in the
// sidebar, and opened in a terminal through `claude attach`.
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'terminal_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// The status of a background session as one of the session states, for
/// its icon.
String jobStatus(BackgroundJob j) => j.needsYou
    ? SessionState.waiting
    : j.done
    ? SessionState.exited
    : j.active
    ? SessionState.working
    : SessionState.idle;

/// One background session in the sidebar.
class JobRow extends StatelessWidget {
  const JobRow({super.key, required this.job, required this.onTap});
  final BackgroundJob job;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final sub = job.needsYou
        ? (job.needs.isNotEmpty ? job.needs : '입력을 기다립니다')
        : job.done
        ? '완료${job.detail.isNotEmpty ? ' · ${job.detail}' : ''}'
        : job.detail;
    final row = InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: Row(
          children: [
            StatusIcon(jobStatus(job)),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(job.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  if (sub.isNotEmpty)
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: job.needsYou ? p.amber : p.muted),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return Tooltip(
      message: [job.intent, if (job.cwd.isNotEmpty) job.cwd].where((s) => s.isNotEmpty).join('\n'),
      waitDuration: const Duration(milliseconds: 600),
      child: job.needsYou
          ? Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: Color.alphaBlend(p.amberSoft, p.panel),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6),
                  side: BorderSide(color: p.amberLine),
                ),
                child: row,
              ),
            )
          : row,
    );
  }
}

/// Opens background session [job] in a terminal, as `claude attach` shows
/// it. Closing the panel leaves it running.
Future<void> showJobTerminal(BuildContext context, ServerConn conn, BackgroundJob job) => showPanel(
  context,
  Scaffold(
    appBar: PanelHeader(title: job.title),
    body: TerminalPanel(ctl: conn.jobTerminal(job)),
  ),
  width: 1000,
  height: 720,
);

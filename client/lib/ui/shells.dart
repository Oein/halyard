// Plain shells in a project's folder, next to its Claude sessions.

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'ports_screen.dart';
import 'terminal_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// Starts a shell in [project]'s folder and shows it.
Future<void> openProjectShell(BuildContext context, ServerConn conn, Project project) async {
  final ShellInfo shell;
  try {
    shell = await conn.openShell(project);
  } on RpcException catch (e) {
    if (context.mounted) {
      showToast(
        context,
        e.code == 'not_found' || e.message.contains('unknown method') ? '서버를 업데이트해야 쓸 수 있습니다' : e.message,
      );
    }
    return;
  } catch (e) {
    if (context.mounted) showToast(context, '$e');
    return;
  }
  if (!context.mounted) return;
  if (WindowScope.of(context) case final w?) {
    w.openShell(shell, title: project.name);
    return;
  }
  await showShellTerminal(context, conn, shell, title: project.name);
}

/// The terminal of [shell]. Closing the panel leaves the shell running; it
/// stays in the sidebar until it exits or is ended there.
Future<void> showShellTerminal(BuildContext context, ServerConn conn, ShellInfo shell, {String? title}) => showPanel(
  context,
  Builder(
    builder: (context) => Scaffold(
      appBar: PanelHeader(
        title: '${title ?? shell.cwd} · ${shell.shell}',
        actions: [
          AsyncActionButton(
            action: () async {
              await guard(context, () => conn.closeShell(shell));
              if (context.mounted) Navigator.pop(context);
            },
            builder: (onPressed, loading) => IconBtn(
              icon: Icons.power_settings_new,
              tooltip: '셸 끝내기',
              onPressed: onPressed,
              loading: loading,
            ),
          ),
        ],
      ),
      body: TerminalPanel(ctl: conn.shellTerminal(shell)),
    ),
  ),
  width: 1000,
  height: 720,
);

/// A shell's row under its project in the sidebar.
class ShellRow extends StatelessWidget {
  const ShellRow({super.key, required this.conn, required this.shell, required this.title});
  final ServerConn conn;
  final ShellInfo shell;
  final String title;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return HoverTile(
      chevron: false,
      tooltip: '눌러서 터미널 열기 · ${shell.cwd}',
      onTap: () => WindowScope.of(context) != null
          ? WindowScope.of(context)!.openShell(shell, title: title)
          : showShellTerminal(context, conn, shell, title: title),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 3, 2, 3),
        child: Row(
          children: [
            Icon(Icons.terminal, size: 14, color: p.muted),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '터미널 · ${shell.shell}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
            ),
            AsyncActionButton(
              action: () => guard(context, () => conn.closeShell(shell)),
              builder: (onPressed, loading) => IconBtn(
                icon: Icons.close,
                tooltip: '셸 끝내기',
                size: 13,
                onPressed: onPressed,
                loading: loading,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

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
String jobStatus(BackgroundJob j) => j.problem != null
    ? SessionState.exited
    : j.needsYou
    ? SessionState.waiting
    : j.done
    ? SessionState.exited
    : j.active
    ? SessionState.working
    : SessionState.idle;

/// One background session in the sidebar.
class JobRow extends StatelessWidget {
  const JobRow({super.key, required this.job, required this.onTap, this.onRemove});
  final BackgroundJob job;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final problem = job.problem;
    final sub =
        problem ??
        (job.needsYou
            ? (job.needs.isNotEmpty ? job.needs : '입력을 기다립니다')
            : job.done
            ? '완료${job.detail.isNotEmpty ? ' · ${job.detail}' : ''}'
            : job.detail);
    Future<void> menu(Offset at) async {
      final v = await showMenu<String>(
        context: context,
        position: menuAt(context, at),
        popUpAnimationStyle: AnimationStyle.noAnimation,
        items: [menuItem('rm', '삭제')],
      );
      if (v == 'rm') onRemove?.call();
    }

    final row = GestureDetector(
      onSecondaryTapUp: onRemove == null ? null : (d) => menu(d.globalPosition),
      child: HoverTile(
        onTap: onTap,
        onLongPress: onRemove == null
            ? null
            : () {
                final box = context.findRenderObject() as RenderBox;
                menu(box.localToGlobal(box.size.centerRight(Offset.zero)));
              },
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
                        style: TextStyle(
                          fontSize: 12,
                          color: problem != null
                              ? Theme.of(context).colorScheme.error
                              : job.needsYou
                              ? p.amber
                              : p.muted,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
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

/// Asks, then removes background session [job]. Returns whether it did.
Future<bool> removeJob(BuildContext context, ServerConn conn, BackgroundJob job) async {
  final ok = await confirmAction(
    context,
    title: '${job.title}을(를) 삭제할까요?',
    body: '백그라운드 세션을 멈추고 목록에서 지웁니다 (claude rm).',
    confirm: '삭제',
    destructive: true,
  );
  if (!ok || !context.mounted) return false;
  return await guard(context, () async {
        await conn.removeJob(job);
        return true;
      }) ??
      false;
}

/// Opens background session [job] in a terminal, as `claude attach` shows
/// it. Closing the panel leaves it running. A session whose folder the
/// server cannot reach would only fail to wake, so that is explained
/// instead.
Future<void> showJobTerminal(BuildContext context, ServerConn conn, BackgroundJob job) => showPanel(
  context,
  Builder(
    builder: (context) => Scaffold(
      appBar: PanelHeader(
        title: job.title,
        actions: [
          AsyncActionButton(
            action: () async {
              if (await removeJob(context, conn, job) && context.mounted) Navigator.pop(context);
            },
            builder: (onPressed, loading) => IconBtn(
              icon: Icons.delete_outline,
              tooltip: '삭제',
              onPressed: onPressed,
              loading: loading,
            ),
          ),
        ],
      ),
      body: job.problem == null ? TerminalPanel(ctl: conn.jobTerminal(job)) : _Unreachable(job: job),
    ),
  ),
  width: 1000,
  height: 720,
);

class _Unreachable extends StatelessWidget {
  const _Unreachable({required this.job});
  final BackgroundJob job;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final denied = job.cwdProblem == 'denied';
    // Centred while it fits; a short pane or a large text size scrolls.
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        primary: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight.isFinite ? box.maxHeight : 0),
          child: Center(child: _content(context, p, denied)),
        ),
      ),
    );
  }

  Widget _content(BuildContext context, Palette p, bool denied) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(denied ? Icons.lock_outline : Icons.folder_off_outlined, color: p.amber),
                const SizedBox(width: 8),
                Expanded(child: Text(job.problem!, style: Theme.of(context).textTheme.titleMedium)),
              ],
            ),
            const SizedBox(height: 8),
            // A deep folder scrolls in three lines of its own.
            SelectableText(job.cwd, style: mono(context), minLines: 1, maxLines: 3),
            const SizedBox(height: 12),
            Text(
              denied
                  ? '시스템이 서버(Sailboat)의 이 폴더 접근을 막고 있어 세션을 깨울 수 없습니다. '
                        'Mac이라면 시스템 설정 → 개인정보 보호 및 보안 → 파일 및 폴더(또는 전체 디스크 접근 권한)에서 '
                        'Halyard를 허용한 뒤 다시 여세요.'
                  : '이 백그라운드 세션이 시작된 폴더가 지워졌거나 옮겨져서 세션을 깨울 수 없습니다. '
                        '필요 없으면 위의 삭제 버튼으로 지우세요.',
              style: TextStyle(color: p.muted),
            ),
          ],
        ),
      ),
    );
  }
}

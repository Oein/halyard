import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../core/transfer.dart';
import '../state/notices.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

class NotificationCenterButton extends StatelessWidget {
  const NotificationCenterButton({super.key, required this.notices});
  final NoticeStore notices;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: notices,
    builder: (context, _) => Badge.count(
      count: notices.unread,
      isLabelVisible: notices.unread > 0,
      child: IconBtn(
        icon: Icons.notifications_none,
        tooltip: '알림 센터',
        onPressed: () {
          // The panel marks these while it is open; the badge clears now.
          final fresh = notices.entries.where((e) => !e.value.read).map((e) => e.value).toSet();
          notices.markRead();
          // What it says is in the list about to open.
          TopToast.dismiss();
          showPanel<void>(context, _NotificationCenter(notices, fresh), width: 560, height: 590);
        },
      ),
    ),
  );
}

class _NotificationCenter extends StatefulWidget {
  const _NotificationCenter(this.notices, this.fresh);
  final NoticeStore notices;

  /// The notices that were unread when the panel opened.
  final Set<AppNotice> fresh;

  @override
  State<_NotificationCenter> createState() => _NotificationCenterState();
}

class _NotificationCenterState extends State<_NotificationCenter> {
  // Groups whose older notices are shown.
  final _open = <Object>{};
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // Keep "5분 전" current while the panel stays open.
    _tick = Timer.periodic(const Duration(seconds: 30), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final notices = widget.notices;
    return ListenableBuilder(
      listenable: notices,
      builder: (context, _) {
        final groups = notices.groups;
        final p = Palette.of(context);
        final rows = <Widget>[];
        for (final group in groups) {
          final id = group.first.value.group ?? group.first.key;
          final open = _open.contains(id);
          rows.add(_row(group.first));
          if (group.length > 1) {
            rows.add(
              _OlderToggle(
                count: group.length - 1,
                open: open,
                onTap: () => setState(() => open ? _open.remove(id) : _open.add(id)),
              ),
            );
            if (open) rows.addAll(group.skip(1).map(_row));
          }
          rows.add(Divider(height: 1, thickness: 1, color: p.border));
        }
        return Scaffold(
          appBar: PanelHeader(
            title: '알림 센터',
            actions: [
              TextButton(
                onPressed: notices.entries.any((e) => !notices.busy(e.key)) ? notices.clear : null,
                child: const Text('모두 지우기'),
              ),
            ],
          ),
          body: groups.isEmpty
              ? const EmptyState(icon: Icons.notifications_none, title: '알림이 없습니다')
              : ListView(padding: const EdgeInsets.only(bottom: 12), children: rows),
        );
      },
    );
  }

  Widget _row(MapEntry<Object, AppNotice> entry) => _NoticeRow(
    key: ValueKey(entry.key),
    notices: widget.notices,
    id: entry.key,
    notice: entry.value,
    unread: widget.fresh.contains(entry.value) || !entry.value.read,
  );
}

class _OlderToggle extends StatelessWidget {
  const _OlderToggle({required this.count, required this.open, required this.onTap});
  final int count;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Padding(
          padding: const EdgeInsets.only(left: 30, right: 12),
          child: Row(
            children: [
              Expanded(
                child: Text(open ? '이전 알림 접기' : '이전 알림 $count개', style: TextStyle(fontSize: 12, color: p.muted)),
              ),
              Icon(open ? Icons.expand_less : Icons.expand_more, size: 18, color: p.muted),
            ],
          ),
        ),
      ),
    );
  }
}

(IconData, String) _kindLook(NoticeKind kind) => switch (kind) {
  NoticeKind.done => (Icons.check_circle_outline, '완료'),
  NoticeKind.permission => (Icons.lock_outline, '권한 요청'),
  NoticeKind.question => (Icons.help_outline, '질문'),
  NoticeKind.error => (Icons.error_outline, '오류'),
  NoticeKind.transfer => (Icons.swap_vert, '전송 중'),
  NoticeKind.info => (Icons.info_outline, ''),
};

class _NoticeRow extends StatefulWidget {
  const _NoticeRow({super.key, required this.notices, required this.id, required this.notice, required this.unread});
  final NoticeStore notices;
  final Object id;
  final AppNotice notice;
  final bool unread;

  @override
  State<_NoticeRow> createState() => _NoticeRowState();
}

class _NoticeRowState extends State<_NoticeRow> {
  bool _hover = false, _focus = false, _expanded = false, _copied = false;

  AppNotice get n => widget.notice;

  void _remove() => widget.notices.remove(widget.id, only: n);

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final notices = widget.notices;
    final sending = notices.uploading(widget.id);
    final lines = n.text.split('\n');
    final title = n.title ?? lines.first;
    final body = n.title != null ? n.body : (lines.length > 1 ? lines.skip(1).join('\n') : null);
    final kind = n.kind ?? (n.progress != null ? NoticeKind.transfer : null);
    final status = n.status ?? (kind == null || kind == NoticeKind.info ? null : _kindLook(kind).$2);
    final tap = n.onUpload != null || n.progress != null
        ? null
        : n.onAction != null
        ? () {
            Navigator.of(context).pop();
            n.onAction!();
          }
        : () => setState(() => _expanded = !_expanded);
    final tone = switch (kind) {
      NoticeKind.done => p.green,
      NoticeKind.permission || NoticeKind.question => p.amber,
      NoticeKind.error => p.red,
      NoticeKind.transfer => p.accent,
      _ => p.muted,
    };
    final showClose = !isDesktop || _hover || _focus;
    final expanded = _expanded && n.onAction == null;
    final theme = Theme.of(context).textTheme;
    final titleStyle = (theme.bodyMedium ?? const TextStyle()).copyWith(
      fontSize: 14,
      fontWeight: FontWeight.w600,
      color: p.text,
    );
    final bodyStyle = (theme.bodyMedium ?? const TextStyle()).copyWith(fontSize: 13, color: p.muted, height: 1.35);

    Widget text(String s, TextStyle style, int lines) => expanded
        ? SelectableText(s, style: style, onTap: () => setState(() => _expanded = false))
        : Text(s, style: style, maxLines: lines, overflow: TextOverflow.ellipsis);

    Widget row = MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Semantics(
        customSemanticsActions: {const CustomSemanticsAction(label: '알림 지우기'): _remove},
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: tap,
            hoverColor: p.hover,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Stack(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(0, 9, 12, 9),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // The unread mark has a place of its own, so rows line up either way.
                        SizedBox(
                          width: 30,
                          height: 20,
                          child: widget.unread
                              ? Center(
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(color: p.accent, shape: BoxShape.circle),
                                    child: const SizedBox(width: 8, height: 8),
                                  ),
                                )
                              : null,
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  // One line, two once the text is scaled up a lot.
                                  Expanded(
                                    child: text(
                                      title,
                                      titleStyle,
                                      MediaQuery.textScalerOf(context).scale(14) > 20 ? 2 : 1,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(ago(n.time), style: TextStyle(fontSize: 12, color: p.muted)),
                                  // Room for the close button laid over the corner.
                                  const SizedBox(width: 34),
                                ],
                              ),
                              if (status != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Row(
                                    children: [
                                      Icon(_kindLook(kind ?? NoticeKind.info).$1, size: 14, color: tone),
                                      const SizedBox(width: 5),
                                      Expanded(
                                        child: Text(
                                          status,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 12, color: tone),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              if (body != null && body.isNotEmpty)
                                Padding(padding: const EdgeInsets.only(top: 3), child: text(body, bodyStyle, 3)),
                              if (n.progress case final progress?)
                                Padding(padding: const EdgeInsets.only(top: 8, bottom: 2), child: _Progress(progress)),
                              if (n.onUpload != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: FilledButton.tonal(
                                      style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
                                      onPressed: sending ? null : () => notices.upload(widget.id, n),
                                      child: Text(sending ? '업로드 중…' : n.actionLabel ?? '업로드'),
                                    ),
                                  ),
                                ),
                              if (expanded)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: TextButton.icon(
                                    style: TextButton.styleFrom(minimumSize: const Size(0, 40)),
                                    onPressed: () async {
                                      await Clipboard.setData(ClipboardData(text: n.text));
                                      if (mounted) setState(() => _copied = true);
                                    },
                                    icon: Icon(_copied ? Icons.check : Icons.copy, size: 16),
                                    label: Text(_copied ? '복사했습니다' : '복사'),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 0,
                    right: 0,
                    child: Focus(
                      canRequestFocus: false,
                      skipTraversal: true,
                      onFocusChange: (f) => setState(() => _focus = f),
                      child: AnimatedOpacity(
                        opacity: showClose ? 1 : 0,
                        duration: const Duration(milliseconds: 120),
                        alwaysIncludeSemantics: true,
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: IconButton(
                            padding: EdgeInsets.zero,
                            iconSize: 18,
                            color: p.muted,
                            tooltip: '알림 지우기',
                            onPressed: sending ? null : _remove,
                            icon: const Icon(Icons.close),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!isDesktop && !sending) {
      row = Dismissible(
        key: ValueKey(('dismiss', widget.id)),
        direction: DismissDirection.endToStart,
        onDismissed: (_) => _remove(),
        background: ColoredBox(
          color: p.redSoft,
          child: Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Icon(Icons.delete_outline, color: p.red),
            ),
          ),
        ),
        child: ColoredBox(color: Theme.of(context).scaffoldBackgroundColor, child: row),
      );
    }
    return row;
  }
}

class _Progress extends StatelessWidget {
  const _Progress(this.progress);
  final ValueListenable<TransferProgress?> progress;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<TransferProgress?>(
    valueListenable: progress,
    builder: (context, at, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: LinearProgressIndicator(value: at?.fraction)),
            if (at?.fraction case final part?) ...[
              const SizedBox(width: 10),
              Text('${(part * 100).floor()}%', style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
        if (at != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TransferFigures(at, color: Theme.of(context).textTheme.bodySmall?.color),
          ),
      ],
    ),
  );
}

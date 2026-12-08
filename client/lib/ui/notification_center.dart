import 'package:flutter/material.dart';

import '../core/transfer.dart';
import '../state/notices.dart';
import 'desktop_chrome.dart';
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
          notices.markRead();
          // What it says is in the list about to open.
          TopToast.dismiss();
          showPanel<void>(
            context,
            _NotificationCenter(notices),
            width: 560,
            height: 590,
          );
        },
      ),
    ),
  );
}

class _NotificationCenter extends StatelessWidget {
  const _NotificationCenter(this.notices);
  final NoticeStore notices;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: const PanelHeader(title: '알림 센터'),
    body: ListenableBuilder(
      listenable: notices,
      builder: (context, _) {
        final entries = notices.entries.toList();
        if (entries.isEmpty) {
          return const EmptyState(
            icon: Icons.notifications_none,
            title: '알림이 없습니다',
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.all(12),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final MapEntry(key: key, value: notice) = entries[index];
            final sending = notices.uploading(key);
            return Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            ago(notice.time),
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                        IconBtn(
                          icon: Icons.close,
                          tooltip: '알림 지우기',
                          onPressed: sending ? null : () => notices.remove(key),
                        ),
                      ],
                    ),
                    SelectableText(notice.text),
                    if (notice.progress case final progress?)
                      Padding(
                        padding: const EdgeInsets.only(top: 10, bottom: 2),
                        child: ValueListenableBuilder<TransferProgress?>(
                          valueListenable: progress,
                          builder: (context, at, _) => Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: LinearProgressIndicator(
                                      value: at?.fraction,
                                    ),
                                  ),
                                  if (at?.fraction case final part?) ...[
                                    const SizedBox(width: 10),
                                    Text(
                                      '${(part * 100).floor()}%',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall,
                                    ),
                                  ],
                                ],
                              ),
                              if (at != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: TransferFigures(
                                    at,
                                    color: Theme.of(
                                      context,
                                    ).textTheme.bodySmall?.color,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (notice.onUpload != null)
                      TextButton(
                        onPressed: sending
                            ? null
                            : () => notices.upload(key, notice),
                        child: Text(sending ? '업로드 중…' : notice.actionLabel!),
                      )
                    else if (notice.onAction != null)
                      TextButton(
                        onPressed: () {
                          Navigator.of(context).pop();
                          notice.onAction!();
                        },
                        child: Text(notice.actionLabel!),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    ),
  );
}

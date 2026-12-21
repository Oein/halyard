// Browses a project's folder on the server: preview files, download them,
// and upload files into the folder being shown.
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/transfer.dart';
import '../platform/background_transfer.dart';
import '../platform/download_parts.dart';
import '../platform/downloads.dart';
import '../state/notices.dart';
import '../state/server_conn.dart';
import 'attachments.dart';
import 'desktop_chrome.dart';
import 'file_links.dart';
import 'theme.dart';
import 'widgets.dart';

class FilesScreen extends StatefulWidget {
  const FilesScreen({super.key, required this.conn, required this.root, required this.title});
  final ServerConn conn;

  /// The folder to start in; the browser does not go above it.
  final String root;
  final String title;

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  late String _path = widget.root;
  FsListing? _listing;
  Object? _error;
  bool _hidden = false;

  /// What is being transferred, and how far along it is.
  String? _busy;
  TransferProgress? _progress;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load([String? path]) async {
    setState(() => _error = null);
    try {
      final l = await widget.conn.listDir(path ?? _path, hidden: _hidden);
      if (!mounted) return;
      setState(() {
        _path = l.path;
        _listing = l;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  String _join(String name) => _path.endsWith('/') ? '$_path$name' : '$_path/$name';

  bool get _atRoot => _path == widget.root || !_path.startsWith(widget.root);

  void _setBusy(String? label, [TransferProgress? progress]) {
    if (!mounted) return;
    setState(() {
      _busy = label;
      _progress = progress;
    });
  }

  /// Runs a download or upload with a progress bar under the path. One
  /// that starts after the page was left (the next file of several) shows
  /// in the notification center, which [notices] is, instead.
  Future<T> _transfer<T>(
    String label,
    Future<T> Function(void Function(TransferProgress) progress) run, {
    NoticeStore? notices,
  }) async {
    if (!mounted) {
      final done = ValueNotifier<TransferProgress?>(null);
      final key = Object();
      final notice = AppNotice(label, progress: done);
      notices?.add(notice, key: key);
      try {
        return await run((v) => done.value = v);
      } finally {
        notices?.remove(key, only: notice);
      }
    }
    _setBusy(label);
    try {
      return await withProgressToast(
        context,
        label,
        (toast) => run((v) {
          _setBusy(label, v);
          toast(v);
        }),
      );
    } finally {
      _setBusy(null);
    }
  }

  void _open(FsEntry e) {
    if (e.dir) {
      _load(_join(e.name));
      return;
    }
    final path = _join(e.name);
    final limit = previewLimitOf(widget.conn);
    if (limit != null && e.size > limit) {
      if (isDesktop) {
        guard(context, () => openServerFileOutside(context, widget.conn, path, e.name));
      } else {
        showToast(
          context,
          '${formatSize(e.size)}라 미리 볼 수 없습니다',
          actionLabel: '내려받기',
          onAction: () {
            if (mounted && _busy == null) _download(e);
          },
        );
      }
      return;
    }
    showServerFilePreview(context, widget.conn, path, e.name);
  }

  /// Downloads [e]. The download is the server connection's, not this
  /// page's: it goes on when the page is left or another server is shown,
  /// waits out a connection that went, and what came of it is told in the
  /// notification center when the page is no longer there to tell it.
  Future<void> _download(FsEntry e) async {
    final label = '${e.name} 내려받는 중';
    final notices = NoticeScope.maybeOf(context);
    // A file of more than one piece takes a while: Android shows it in the
    // notifications too, and keeps at it while the app is not in front.
    final shown = e.size > transferPiece ? BackgroundTransfer.start(label, size: e.size) : null;
    Downloaded? got;
    SavedDownload? saved;
    try {
      got = await guard(
        context,
        () => _transfer(
          label,
          (p) => widget.conn.download(
            _join(e.name),
            progress: (at) {
              p(at);
              shown?.update(at);
            },
          ),
        ),
      );
      // Straight into the Downloads folder, as a browser does (on iOS the
      // app's folder in the Files app). Where the app may not write there
      // (Android 9 and older), or it fails, the system asks where to save.
      if (got != null) {
        try {
          saved = got.file != null
              ? await Downloads.saveFile(e.name, got.file!)
              : await Downloads.save(e.name, got.bytes!);
        } catch (_) {}
      }
    } finally {
      unawaited(
        shown?.end(
          title: e.name,
          body: saved != null
              ? '${Downloads.folderName}에 저장했습니다 · ${formatSize(got!.length)}'
              : got == null
              ? '내려받지 못했습니다'
              : null,
        ),
      );
    }
    final file = got;
    if (file == null) return;
    if (saved != null) {
      final said = '${Downloads.folderName}에 저장했습니다: ${saved.name}';
      final reveal = saved.path == null ? null : () => Downloads.reveal(saved!);
      if (mounted) {
        showToast(context, said, actionLabel: reveal == null ? null : '폴더에서 보기', onAction: reveal);
      } else {
        notices?.add(AppNotice(said, actionLabel: reveal == null ? null : '폴더에서 보기', onAction: reveal));
      }
      return;
    }
    Future<bool> ask() async {
      final picked = await FilePicker.saveFile(fileName: e.name, bytes: await file.read());
      if (picked != null) await file.discard();
      return picked != null;
    }

    if (!mounted) {
      // Asked from the notification center, when the user is there for it.
      // Not taken up, the file goes with the other parts no one came for.
      if (notices == null) return file.discard();
      final key = Object();
      notices.add(
        AppNotice(
          '${e.name}을 내려받았습니다',
          actionLabel: '저장',
          onAction: () async {
            try {
              if (await ask()) notices.add(AppNotice('${e.name}을 저장했습니다'), key: key);
            } catch (err) {
              notices.add(AppNotice('$err', kind: NoticeKind.error));
            }
          },
        ),
        key: key,
      );
      return;
    }
    final picked = await guard(context, ask);
    if (picked != true) await file.discard();
    if (picked == true && mounted) showToast(context, '${e.name}을 저장했습니다');
  }

  Future<void> _pickAndUpload() async {
    final files = await pickUploads(context);
    if (files.isEmpty || !mounted) return;
    await _upload(files);
  }

  /// Uploads [files], asking once about all that are already there and
  /// telling of all failures in one toast at the end (dozens of dropped
  /// files would otherwise ask, or fail, one dialog or toast at a time).
  /// Like a download, the upload goes on when the page is left: the files
  /// already on the server are then left as they are.
  Future<void> _upload(List<UploadSource> files) async {
    var sent = 0;
    final conflicts = <UploadSource>[];
    final failed = <String>[];
    Object? lastError;
    final notices = NoticeScope.maybeOf(context);
    var size = 0;
    for (final f in files) {
      try {
        size += await f.length();
      } catch (_) {}
    }
    final shown = size > transferPiece
        ? BackgroundTransfer.start(
            files.length == 1 ? '${files.single.name} 올리는 중' : '파일 ${files.length}개 올리는 중',
            size: size,
          )
        : null;
    var n = 0;
    Future<void> put(UploadSource f, bool overwrite) {
      final label = '${f.name} 올리는 중';
      final title = files.length == 1 ? label : '$label (${++n}/${files.length})';
      return _transfer(
        label,
        (p) => widget.conn.writeFile(
          _join(f.name),
          f,
          overwrite: overwrite,
          progress: (at) {
            p(at);
            shown?.update(at, label: title);
          },
        ),
        notices: notices,
      );
    }

    var said = '';
    try {
      for (final f in files) {
        try {
          await put(f, false);
          sent++;
        } on RpcException catch (e) {
          if (e.code == 'conflict') {
            conflicts.add(f);
          } else {
            failed.add(f.name);
            lastError = e;
          }
        } catch (e) {
          failed.add(f.name);
          lastError = e;
        }
      }
      if (conflicts.isNotEmpty && mounted) {
        n -= conflicts.length;
        final replace = conflicts.length == 1
            ? await confirmAction(
                context,
                title: '${conflicts.first.name}이 이미 있습니다',
                body: '서버의 파일을 올린 파일로 바꿀까요?',
                confirm: '바꾸기',
                destructive: true,
              )
            : await _confirmReplaceAll([for (final f in conflicts) f.name]);
        for (final f in replace ? conflicts : const <UploadSource>[]) {
          try {
            await put(f, true);
            sent++;
          } catch (e) {
            failed.add(f.name);
            lastError = e;
          }
        }
      } else if (conflicts.isNotEmpty) {
        // No one to ask whether to replace them.
        failed.addAll([for (final f in conflicts) f.name]);
        lastError = RpcException('conflict', '${conflicts.first.name}이 이미 있습니다');
      }
      if (failed.isEmpty) {
        said = sent == 0
            ? ''
            : sent == 1
            ? '올렸습니다'
            : '$sent개 파일을 올렸습니다';
      } else if (failed.length == 1 && sent == 0) {
        said = '${failed.single}을 올리지 못했습니다: $lastError';
      } else {
        final names = [...failed.take(3), if (failed.length > 3) '외 ${failed.length - 3}개'].join(', ');
        said = '${sent > 0 ? '$sent개를 올렸고 ' : ''}${failed.length}개 파일을 올리지 못했습니다: $names';
      }
    } finally {
      unawaited(shown?.end(title: '파일 올리기', body: said.isEmpty ? null : said));
    }
    if (!mounted) {
      if (said.isNotEmpty) notices?.add(AppNotice(said));
      return;
    }
    await _load();
    if (!mounted || said.isEmpty) return;
    if (failed.length == 1 && sent == 0) {
      await showError(context, lastError!);
    } else {
      showToast(context, said);
    }
  }

  /// Asks once whether to replace the files of [names] already on the
  /// server: all of them, or none.
  Future<bool> _confirmReplaceAll(List<String> names) async {
    const shown = 200;
    final r = await showAppDialog<bool>(
      context: context,
      builder: (context) {
        final p = Palette.of(context);
        return AlertDialog(
          titlePadding: dialogTitlePadding(context),
          contentPadding: dialogContentPadding(context),
          title: Text('${names.length}개 파일이 이미 있습니다', style: Theme.of(context).textTheme.titleMedium),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('서버의 파일을 올린 파일로 바꿀까요?'),
                const SizedBox(height: 10),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 180),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final n in names.take(shown))
                          Tooltip(
                            message: n,
                            waitDuration: rowTooltipWait,
                            child: Text(
                              n,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: mono(context, color: p.muted),
                            ),
                          ),
                        if (names.length > shown)
                          Text('외 ${names.length - shown}개', style: TextStyle(fontSize: 12, color: p.muted)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('건너뛰기')),
            FilledButton(
              autofocus: true,
              style: FilledButton.styleFrom(backgroundColor: p.red, foregroundColor: p.onAccent),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('모두 바꾸기'),
            ),
          ],
        );
      },
    );
    return r ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final rel = _path.startsWith(widget.root) ? _path.substring(widget.root.length) : _path;
    final crumbs = rel.split('/').where((s) => s.isNotEmpty).toList();
    final listing = _listing;
    final canGoUp = !_atRoot && listing?.parent != null;
    // On a phone the browser is a page of its own: the system's back goes
    // up a folder before it leaves, and the app bar's leaves at once (the
    // arrow beside the path goes up). In a desktop dialog, Esc and the
    // close button still close it.
    return PopScope(
      canPop: isDesktop || !canGoUp,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && canGoUp) _load(listing!.parent);
      },
      child: Scaffold(
        appBar: PanelHeader(
          title: widget.title,
          onBack: () => Navigator.pop(context),
          actions: [
            IconBtn(
              icon: _hidden ? Icons.visibility : Icons.visibility_off_outlined,
              tooltip: _hidden ? '숨김 파일 감추기' : '숨김 파일 보기',
              onPressed: () {
                setState(() => _hidden = !_hidden);
                _load();
              },
            ),
            IconBtn(icon: Icons.refresh, tooltip: '새로 고침', onPressed: _load),
            IconBtn(
              icon: Icons.upload_outlined,
              tooltip: '이 폴더에 올리기',
              onPressed: _busy == null ? _pickAndUpload : null,
            ),
          ],
        ),
        body: FileDropZone(
          label: '놓으면 이 폴더에 올립니다',
          onFiles: (files) => _busy == null ? _upload(files) : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Where we are: the project folder, then each folder below it.
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
                child: Row(
                  children: [
                    IconBtn(
                      icon: Icons.arrow_upward,
                      tooltip: '상위 폴더',
                      onPressed: canGoUp ? () => _load(listing!.parent) : null,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        reverse: true,
                        child: Row(
                          children: [
                            _Crumb(widget.title, onTap: () => _load(widget.root)),
                            for (var i = 0; i < crumbs.length; i++) ...[
                              Icon(Icons.chevron_right, size: 14, color: p.muted),
                              _Crumb(crumbs[i], onTap: () => _load([widget.root, ...crumbs.take(i + 1)].join('/'))),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_busy != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _busy!,
                              style: TextStyle(fontSize: 12, color: p.muted),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(width: 120, child: LinearProgressIndicator(value: _progress?.fraction)),
                        ],
                      ),
                      // Its line is there from the start, so the list
                      // below does not jump when the first piece arrives.
                      TransferFigures(_progress, color: p.muted),
                    ],
                  ),
                ),
              Divider(height: 1, color: p.border),
              Expanded(
                child: switch ((listing, _error)) {
                  (_, final e?) => EmptyState(icon: Icons.error_outline, title: '폴더를 열지 못했습니다', body: '$e'),
                  (null, _) => const Center(child: CircularProgressIndicator()),
                  (final l?, _) when l.entries.isEmpty => const EmptyState(icon: Icons.folder_open, title: '빈 폴더'),
                  (final l?, _) => ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    // Every row is one height: a jump to the end of thousands
                    // lays out only the rows it lands on.
                    itemExtent: 34,
                    itemCount: l.entries.length,
                    itemBuilder: (context, i) => _EntryRow(
                      e: l.entries[i],
                      onTap: () => _open(l.entries[i]),
                      onDownload: _busy == null ? () => _download(l.entries[i]) : null,
                    ),
                  ),
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Crumb extends StatelessWidget {
  const _Crumb(this.text, {required this.onTap});
  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    borderRadius: rowRadius,
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Text(text, style: const TextStyle(fontSize: 13)),
    ),
  );
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({required this.e, required this.onTap, required this.onDownload});
  final FsEntry e;
  final VoidCallback onTap;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return InkWell(
      onTap: onTap,
      hoverColor: p.hover,
      child: SizedBox(
        height: 34,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Icon(
                e.dir ? (e.git ? Icons.source_outlined : Icons.folder_outlined) : attachIcon(e.name),
                size: 16,
                color: e.dir ? p.accent : p.muted,
              ),
              const SizedBox(width: 10),
              // Names that differ only at their end (screenshots, builds)
              // read in full on hover or a long press.
              Expanded(
                child: Tooltip(
                  message: e.name,
                  waitDuration: rowTooltipWait,
                  child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
              const SizedBox(width: 6),
              if (!e.dir) ...[
                Text(formatSize(e.size), style: TextStyle(fontSize: 11, color: p.muted)),
                const SizedBox(width: 4),
                IconBtn(icon: Icons.download_outlined, tooltip: '내려받기', size: 15, onPressed: onDownload),
              ] else
                Icon(Icons.chevron_right, size: 16, color: p.muted),
            ],
          ),
        ),
      ),
    );
  }
}

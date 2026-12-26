// Browses a project's folder on the server: preview files, download them,
// and upload files into the folder being shown.
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  const FilesScreen({
    super.key,
    required this.conn,
    required this.root,
    required this.title,
    this.pickFiles = false,
    this.searchProject,
  }) : assert(pickFiles || searchProject == null);
  final ServerConn conn;

  /// The folder to start in; the browser does not go above it.
  final String root;
  final String title;

  /// Return selected paths relative to [root], with slash separators.
  /// This mode never previews, transfers or reads file contents.
  final bool pickFiles;

  /// Session file completion returns paths relative to [root], directories
  /// ending in "/". Only offered when the picker has a matching session.
  final Future<List<String>> Function(String query)? searchProject;

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  final _selected = <String>{};
  late String _path = widget.root;
  late final bool _windows = RegExp(r'^[A-Za-z]:[\\/]|^\\\\').hasMatch(widget.root);
  late final String _root = _slashes(widget.root).replaceFirst(RegExp(r'/+$'), '');

  String _slashes(String path) => _windows ? path.replaceAll('\\', '/') : path;
  String _native(String path) => _windows ? path.replaceAll('/', '\\') : path;

  // Use the remote platform's path rules. A textual prefix alone would
  // include siblings such as /app2 when selecting from /app.
  String? _relative(String path) {
    final full = _slashes(path).replaceFirst(RegExp(r'/+$'), '');
    final base = _windows ? _root.toLowerCase() : _root;
    final candidate = _windows ? full.toLowerCase() : full;
    if (candidate == base) return '';
    if (!candidate.startsWith('$base/')) return null;
    final rel = full.substring(_root.length + 1);
    if (rel.split('/').any((s) => s.isEmpty || s == '.' || s == '..' || (_windows && s.contains(':')))) {
      return null;
    }
    return rel;
  }

  bool _validName(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !_slashes(name).contains('/') &&
      (!_windows || !name.contains(':'));

  FsListing? _listing;
  Object? _error;
  bool _hidden = false;
  int _request = 0;
  String? _failedPath;
  final _search = TextEditingController();
  final _focus = FocusNode();
  List<String>? _names;
  List<FsEntry> _matches = const [];
  bool _wholeProject = false;
  bool get _projectResults => _wholeProject && _search.text.trim().isNotEmpty;
  Timer? _debounce;
  int _lookup = 0;
  bool _searching = false;
  Object? _searchError;

  /// What is being transferred, and how far along it is.
  String? _busy;
  TransferProgress? _progress;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _filter() {
    _debounce?.cancel();
    final lookup = ++_lookup;
    _searchError = null;
    _searching = _projectResults;
    if (_searching) {
      _matches = const [];
      final query = _search.text.trim();
      _debounce = Timer(const Duration(milliseconds: 200), () => _findPaths(query, lookup));
      return;
    }
    final entries = _listing?.entries ?? const <FsEntry>[];
    final query = _search.text.trim().toLowerCase();
    if (query.isEmpty) {
      _matches = entries;
      return;
    }
    // Fold once per directory, not for every keystroke or progress update.
    final names = _names ??= [for (final e in entries) e.name.toLowerCase()];
    _matches = [
      for (int i = 0; i < entries.length; i++)
        if (names[i].contains(query)) entries[i],
    ];
  }

  Future<void> _findPaths(String query, int lookup) async {
    try {
      final paths = await widget.searchProject!(query);
      if (!mounted || _lookup != lookup) return;
      final matches = <FsEntry>[];
      for (final path in paths.toSet()) {
        final dir = path.endsWith('/');
        final name = dir ? path.substring(0, path.length - 1) : path;
        final parts = name.split('/');
        if (!parts.every(_validName) || (!_hidden && parts.any((part) => part.startsWith('.')))) continue;
        matches.add(FsEntry(name: name, dir: dir));
      }
      setState(() {
        _searching = false;
        _matches = matches;
      });
    } catch (e) {
      if (!mounted || _lookup != lookup) return;
      setState(() {
        _searchError = e;
        _searching = false;
      });
    }
  }

  void _clearSearch() {
    _search.clear();
    setState(_filter);
  }

  void _find() {
    _focus.requestFocus();
    _search.selection = TextSelection(baseOffset: 0, extentOffset: _search.text.length);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load([String? path]) async {
    final request = ++_request;
    final target = path ?? _path;
    setState(() => _error = null);
    try {
      if (widget.pickFiles && _relative(target) == null) throw StateError('프로젝트 밖의 폴더입니다.');
      final l = await widget.conn.listDir(target, hidden: _hidden);
      if (!mounted || request != _request) return;
      if (widget.pickFiles && (_relative(l.path) == null || l.entries.any((e) => !_validName(e.name)))) {
        throw StateError('프로젝트 안의 파일만 선택할 수 있습니다.');
      }
      if (l.path != _path || (path != null && _projectResults)) {
        _search.clear();
        _focus.unfocus();
      }
      setState(() {
        _path = l.path;
        _listing = l;
        _names = null;
        _filter();
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _failedPath = target;
        _error = e;
      });
    }
  }

  String _join(String name) {
    final dir = _slashes(_path);
    return _native(dir.endsWith('/') ? '$dir$name' : '$dir/$name');
  }

  String _entryPath(FsEntry e) => _projectResults ? _native('$_root/${e.name}') : _join(e.name);

  bool get _atRoot => _relative(_path)?.isEmpty ?? true;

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
    final path = _entryPath(e);
    if (e.dir) {
      _load(path);
      return;
    }
    if (widget.pickFiles) {
      final relative = _relative(path);
      if (relative == null || relative.isEmpty) return;
      setState(() {
        if (!_selected.add(relative)) _selected.remove(relative);
      });
      return;
    }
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
    // Navigating while a batch is uploading must not redirect later files.
    final folder = _path.endsWith('/') ? _path : '$_path/';
    final request = _request;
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
          '$folder${f.name}',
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
    if (request == _request) await _load();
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
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyF, control: true): _find,
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _find,
      if (_search.text.isNotEmpty)
        const SingleActivator(LogicalKeyboardKey.escape): () {
          _clearSearch();
          _focus.unfocus();
        },
    },
    child: Focus(autofocus: true, child: _browser(context)),
  );

  void _review() {
    _focus.unfocus();
    final paths = _selected.toList();
    showAppDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, redraw) => AlertDialog(
          title: Text('선택한 파일 ${paths.length}개'),
          content: SizedBox(
            width: 440,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: paths.length,
              itemBuilder: (context, index) => ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(paths[index]),
                trailing: IconButton(
                  tooltip: '선택 해제',
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: () {
                    final removed = paths.removeAt(index);
                    setState(() => _selected.remove(removed));
                    if (paths.isEmpty) {
                      Navigator.pop(context);
                    } else {
                      redraw(() {});
                    }
                  },
                ),
              ),
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기'))],
        ),
      ),
    );
  }

  Widget _selectionBar() => SafeArea(
    top: false,
    minimum: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    child: Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(Icons.checklist, size: 18),
              label: Text('${_selected.length}개 선택', overflow: TextOverflow.ellipsis),
              onPressed: _selected.isEmpty ? null : _review,
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: _selected.isEmpty ? null : () => Navigator.pop(context, _selected.toList()),
          child: const Text('첨부'),
        ),
      ],
    ),
  );

  Widget _dropZone({required Widget child}) => widget.pickFiles
      ? child
      : FileDropZone(label: '놓으면 이 폴더에 올립니다', onFiles: (files) => _busy == null ? _upload(files) : null, child: child);

  Widget _searchBar() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: _search,
            focusNode: _focus,
            autocorrect: false,
            onChanged: (_) => setState(_filter),
            textInputAction: TextInputAction.search,
            onSubmitted: (_) {
              if (_error == null && _matches.length == 1) _open(_matches.single);
            },
            decoration: InputDecoration(
              hintText: widget.searchProject == null
                  ? '현재 폴더에서 이름 검색'
                  : _wholeProject
                  ? '파일명, 경로 검색'
                  : '이름 검색',
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconBtn(icon: Icons.clear, tooltip: '검색 지우기', onPressed: _clearSearch),
            ),
          ),
        ),
        if (widget.searchProject != null) ...[
          const SizedBox(width: 10),
          DropdownButtonHideUnderline(
            child: DropdownButton<bool>(
              isDense: isDesktop,
              value: _wholeProject,
              style: Theme.of(context).textTheme.bodyMedium,
              items: const [
                DropdownMenuItem(value: false, child: Text('현재 폴더')),
                DropdownMenuItem(value: true, child: Text('프로젝트 전체')),
              ],
              onChanged: (value) {
                if (value == null || value == _wholeProject) return;
                _wholeProject = value;
                setState(_filter);
                _focus.requestFocus();
              },
            ),
          ),
        ],
      ],
    ),
  );

  Widget _browser(BuildContext context) {
    final p = Palette.of(context);
    final rel = _relative(_path) ?? _path;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final compact = keyboard > 0 && MediaQuery.sizeOf(context).height - keyboard < 310;
    final crumbs = rel.split('/').where((s) => s.isNotEmpty).toList();
    final listing = _listing;
    final entries = _matches;
    final canGoUp = !_atRoot && listing?.parent != null;
    // On a phone the browser is a page of its own: the system's back goes
    // up a folder before it leaves, and the app bar's leaves at once (the
    // arrow beside the path goes up). In a desktop dialog, Esc and the
    // close button still close it.
    return PopScope(
      canPop: isDesktop || (!canGoUp && _search.text.isEmpty),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_search.text.isNotEmpty) {
          _clearSearch();
        } else if (canGoUp) {
          _load(listing!.parent);
        }
      },
      child: Scaffold(
        appBar: PanelHeader(
          title: widget.pickFiles ? '프로젝트 파일 선택' : widget.title,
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
            if (widget.pickFiles && compact && _selected.isNotEmpty)
              TextButton(
                onPressed: () => Navigator.pop(context, _selected.toList()),
                child: Text('${_selected.length}개 첨부'),
              ),
            if (!widget.pickFiles)
              IconBtn(
                icon: Icons.upload_outlined,
                tooltip: '이 폴더에 올리기',
                onPressed: _busy == null ? _pickAndUpload : null,
              ),
          ],
        ),
        body: _dropZone(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Hide the path temporarily while a landscape keyboard is up.
              if (!compact)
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
                      Flexible(
                        child: SingleChildScrollView(
                          key: ValueKey(_path),
                          scrollDirection: Axis.horizontal,
                          reverse: true,
                          child: Row(
                            children: [
                              _Crumb(widget.title, onTap: () => _load(widget.root)),
                              for (var i = 0; i < crumbs.length; i++) ...[
                                Icon(Icons.chevron_right, size: 14, color: p.muted),
                                _Crumb(
                                  crumbs[i],
                                  onTap: () => _load(_native([_root, ...crumbs.take(i + 1)].join('/'))),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              _searchBar(),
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
                  (_, final e?) => EmptyState(
                    icon: Icons.error_outline,
                    title: '폴더를 열지 못했습니다',
                    body: '$e',
                    action: Wrap(
                      alignment: WrapAlignment.center,
                      children: [
                        if (listing != null)
                          TextButton(onPressed: () => setState(() => _error = null), child: const Text('목록으로')),
                        TextButton(onPressed: () => _load(_failedPath), child: const Text('다시 시도')),
                      ],
                    ),
                  ),
                  (_, _) when _searchError != null => EmptyState(
                    icon: Icons.error_outline,
                    title: '프로젝트를 검색하지 못했습니다',
                    body: '$_searchError',
                    action: TextButton(onPressed: () => setState(_filter), child: const Text('다시 시도')),
                  ),
                  (_, _) when _searching || listing == null => const Center(child: CircularProgressIndicator()),
                  (final l?, _) when !_projectResults && l.entries.isEmpty => const EmptyState(
                    icon: Icons.folder_open,
                    title: '빈 폴더',
                  ),
                  (_, _) when entries.isEmpty => EmptyState(
                    icon: Icons.search_off,
                    title: '일치하는 파일이나 폴더가 없습니다',
                    action: TextButton(onPressed: _clearSearch, child: const Text('검색 지우기')),
                  ),
                  (_, _) => ListView.builder(
                    key: ValueKey((_path, _wholeProject, _search.text)),
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    // Local directories can have thousands of rows. Keep
                    // those fixed-height, let project hits show a parent too.
                    itemExtent: _projectResults ? null : (isDesktop ? 34 : 48),
                    itemCount: entries.length,
                    itemBuilder: (context, i) => _EntryRow(
                      e: entries[i],
                      onTap: () => _open(entries[i]),
                      selected: widget.pickFiles ? _selected.contains(_relative(_entryPath(entries[i]))) : null,
                      projectResult: _projectResults,
                      onDownload: !widget.pickFiles && _busy == null ? () => _download(entries[i]) : null,
                    ),
                  ),
                },
              ),
              if (widget.pickFiles && !compact) _selectionBar(),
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
      padding: EdgeInsets.symmetric(horizontal: isDesktop ? 4 : 10, vertical: isDesktop ? 2 : 12),
      child: Text(text, style: const TextStyle(fontSize: 13)),
    ),
  );
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({
    required this.e,
    required this.onTap,
    required this.onDownload,
    required this.projectResult,
    this.selected,
  });
  final bool? selected;
  final bool projectResult;
  final FsEntry e;
  final VoidCallback onTap;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final slash = projectResult ? e.name.lastIndexOf('/') : -1;
    final fileName = e.name.substring(slash + 1);
    final row = InkWell(
      onTap: onTap,
      hoverColor: p.hover,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: isDesktop ? 34 : 48),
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
                  child: slash < 0
                      ? Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis)
                      : Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
                              Text(
                                e.name.substring(0, slash),
                                style: TextStyle(fontSize: 11, color: p.muted),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 6),
              if (!e.dir) ...[
                if (!projectResult) ...[
                  Text(formatSize(e.size), style: TextStyle(fontSize: 11, color: p.muted)),
                  const SizedBox(width: 4),
                ],
                if (selected != null)
                  Icon(
                    selected! ? Icons.check_box : Icons.check_box_outline_blank,
                    color: selected! ? p.accent : p.muted,
                    size: 20,
                  )
                else
                  IconBtn(
                    icon: Icons.download_outlined,
                    tooltip: '내려받기',
                    size: isDesktop ? 15 : 18,
                    boxSize: isDesktop ? null : 48,
                    onPressed: onDownload,
                  ),
              ] else
                Icon(Icons.chevron_right, size: 16, color: p.muted),
            ],
          ),
        ),
      ),
    );
    if (e.dir || selected == null) return row;
    return Semantics(
      checked: selected,
      child: Ink(color: selected! ? p.accentSoft : null, child: row),
    );
  }
}

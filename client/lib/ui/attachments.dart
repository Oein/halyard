// Files attached to messages: thumbnails in the chat, and a preview that
// shows images, plays video and audio, and reads text files.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../core/transfer.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';
import '../state/notices.dart';
import '../platform/downloads.dart';
import '../platform/os.dart';

enum AttachKind { image, video, audio, other }

const _image = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'heic'};
const _video = {'mp4', 'mov', 'm4v', 'webm', 'mkv'};
const _audio = {'mp3', 'm4a', 'aac', 'wav', 'ogg', 'flac', 'opus'};

AttachKind attachKind(String name) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  if (_image.contains(ext)) return AttachKind.image;
  if (_video.contains(ext)) return AttachKind.video;
  if (_audio.contains(ext)) return AttachKind.audio;
  return AttachKind.other;
}

IconData attachIcon(String name) => switch (attachKind(name)) {
  AttachKind.image => Icons.image_outlined,
  AttachKind.video => Icons.movie_outlined,
  AttachKind.audio => Icons.audiotrack_outlined,
  AttachKind.other => Icons.insert_drive_file_outlined,
};

/// A file sent with a message; [id] is its name in the session's uploads.
class Attachment {
  Attachment(this.id);
  final String id;

  /// The original name: upload ids are `<8 hex>-<name>`.
  String get name => id.replaceFirst(RegExp(r'^(?:[0-9a-f]{8}|[0-9a-f]{32})-'), '');
}

final _attachedLine = RegExp(r'\n*^Attached file: (.+)$', multiLine: true);

/// Splits the `Attached file: <path>` lines sailboat appends off a prompt.
(String, List<Attachment>) splitAttachments(String text) {
  final files = [for (final m in _attachedLine.allMatches(text)) Attachment(m.group(1)!.trim().split('/').last)];
  if (files.isEmpty) return (text, files);
  return (text.replaceAll(_attachedLine, '').trimRight(), files);
}

/// Fetches an attachment's bytes; provided by the session view.
class AttachmentScope extends InheritedWidget {
  const AttachmentScope({super.key, required this.load, this.read, required super.child});
  final Future<Uint8List> Function(String id) load;

  /// Fetches any file on the server by path, e.g. an image Claude read.
  /// [at] names the call that read it: the same path may hold another file
  /// by the next one.
  final Future<Uint8List> Function(String path, String at)? read;

  static AttachmentScope? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AttachmentScope>();

  @override
  bool updateShouldNotify(AttachmentScope old) => old.load != load || old.read != read;
}

/// The attachments of a sent message: image thumbnails and file chips.
/// A few show as they are; more come as small tiles, two rows of them
/// and "N개 더 보기" for the rest, whose thumbnails are only built (and
/// fetched) once shown.
class AttachmentStrip extends StatefulWidget {
  const AttachmentStrip(this.files, {super.key});
  final List<Attachment> files;

  /// Up to this many images keep their full-size thumbnails.
  static const few = 4;

  /// The small tiles' size, when there are more.
  static const tile = Size(96, 72);

  @override
  State<AttachmentStrip> createState() => _AttachmentStripState();
}

class _AttachmentStripState extends State<AttachmentStrip> {
  /// Rows of tiles shown beyond the first two.
  int _more = 0;

  /// Rows each "더 보기" adds.
  static const _page = 6;
  static const _gap = 6.0;

  @override
  Widget build(BuildContext context) {
    final load = AttachmentScope.of(context)?.load;
    if (load == null) return const SizedBox();
    final files = widget.files;
    final images = files.where((f) => attachKind(f.name) == AttachKind.image).length;
    Widget item(Attachment f, {bool small = false}) => attachKind(f.name) == AttachKind.image
        ? FileThumb(
            name: f.name,
            cacheKey: 'attachment:${f.id}',
            load: () => load(f.id),
            size: small ? AttachmentStrip.tile : null,
          )
        : FileChip(name: f.name, load: () => load(f.id));
    if (images <= AttachmentStrip.few && files.length <= AttachmentStrip.few + 2) {
      return Wrap(spacing: _gap, runSpacing: _gap, children: [for (final f in files) item(f)]);
    }
    return LayoutBuilder(
      builder: (context, box) {
        // As many tiles as fit across, two rows of them to begin with.
        final across = math.max(1, ((box.maxWidth + _gap) / (AttachmentStrip.tile.width + _gap)).floor());
        final rows = 2 + _more;
        var count = math.max(AttachmentStrip.few, across * rows);
        // The last few come with the rest, rather than behind a button.
        if (count + 2 >= files.length) count = files.length;
        final hidden = files.length - count;
        final more = MoreButton(
          start: true,
          up: false,
          label: '$hidden개 더 보기',
          onTap: () => setState(() => _more += _page),
        );
        final fold = MoreButton(start: true, up: true, label: '접기', onTap: () => setState(() => _more = 0));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: _gap,
              runSpacing: _gap,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [for (final f in files.take(count)) item(f, small: true)],
            ),
            if (hidden > 0 || _more > 0)
              SelectionContainer.disabled(
                child: Wrap(spacing: 12, children: [if (hidden > 0) more, if (_more > 0) fold]),
              ),
          ],
        );
      },
    );
  }
}

/// An image as a thumbnail; tapping it opens the preview. The hover is a
/// translucent wash over the image, which would hide ink drawn under it.
class FileThumb extends StatefulWidget {
  const FileThumb({super.key, required this.name, required this.load, this.cacheKey, this.size});
  final String name;
  final Future<Uint8List> Function() load;

  /// A tile of this size, the image filling it; by default the image
  /// keeps its shape, up to 240x160.
  final Size? size;

  static const _max = Size(240, 160);

  /// Names the file across thumbnails (`attachment:<id>`, `read:<path>`):
  /// one built again (scrolled away and back, its row rebuilt) shows the
  /// bytes already fetched, with no empty frame while they come again. An
  /// image reloading under the pointer changed the row's height, which
  /// moved the pointer out and in again, and it flickered on and on.
  final String? cacheKey;

  /// Fetched thumbnails by [cacheKey], the most recent last: the fetch,
  /// and its bytes once they came (shown at once by the next thumbnail).
  static final _cache = <String, ({Future<Uint8List> fetch, Uint8List? bytes})>{};
  static const _cacheSize = 64;

  static Future<Uint8List> _fetch(String? key, Future<Uint8List> Function() load) {
    if (key == null) return load();
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
      return hit.fetch;
    }
    final f = load();
    _cache[key] = (fetch: f, bytes: null);
    f.then(
      (bytes) {
        if (identical(_cache[key]?.fetch, f)) _cache[key] = (fetch: f, bytes: bytes);
      },
      // A failed fetch is not kept, so a later one tries again.
      onError: (Object _) {
        if (identical(_cache[key]?.fetch, f)) _cache.remove(key);
      },
    );
    while (_cache.length > _cacheSize) {
      _cache.remove(_cache.keys.first);
    }
    return f;
  }

  static Uint8List? _cached(String? key) => key == null ? null : _cache[key]?.bytes;

  @override
  State<FileThumb> createState() => _FileThumbState();
}

class _FileThumbState extends State<FileThumb> {
  bool _hover = false;

  // Kept across hover rebuilds, which would otherwise fetch it again.
  late Future<Uint8List> _data = FileThumb._fetch(widget.cacheKey, widget.load);

  @override
  void didUpdateWidget(FileThumb old) {
    super.didUpdateWidget(old);
    if (old.name != widget.name || old.cacheKey != widget.cacheKey) {
      _data = FileThumb._fetch(widget.cacheKey, widget.load);
    }
  }

  /// The bytes as a picture decoded at the size it is shown, not at a
  /// phone photo's: a dozen 12 MP photos took hundreds of MB.
  ImageProvider _image(BuildContext context, Uint8List data) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final tile = widget.size;
    // A tile is covered, so the image's shorter side has to fill it: a box
    // twice the tile's longer side does for a phone's portrait screenshot
    // (9:16) as for a panorama, where one of the tile's own size left a
    // portrait image 54 px wide stretched over 96.
    final box = tile == null ? FileThumb._max : Size.square(2 * math.max(tile.width, tile.height));
    return ResizeImage(
      MemoryImage(data),
      width: (box.width * dpr).round(),
      height: (box.height * dpr).round(),
      policy: ResizeImagePolicy.fit,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final tile = widget.size;
    return Tooltip(
      message: widget.name,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => showAttachment(context, widget.name, widget.load),
          child: Container(
            constraints: tile != null
                ? BoxConstraints.tight(tile)
                : BoxConstraints(
                    maxWidth: FileThumb._max.width,
                    maxHeight: FileThumb._max.height,
                    minWidth: 48,
                    minHeight: 48,
                  ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: p.border),
            ),
            foregroundDecoration: _hover ? BoxDecoration(color: p.hover, borderRadius: BorderRadius.circular(6)) : null,
            clipBehavior: Clip.antiAlias,
            child: FutureBuilder(
              future: _data,
              initialData: FileThumb._cached(widget.cacheKey),
              builder: (context, snap) => switch (snap) {
                AsyncSnapshot(:final data?) => Image(
                  image: _image(context, data),
                  fit: tile != null ? BoxFit.cover : BoxFit.contain,
                  gaplessPlayback: true,
                ),
                AsyncSnapshot(hasError: true) => Icon(Icons.broken_image_outlined, color: p.muted),
                _ => const SizedBox(width: 48, height: 48),
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// A file as a chip; tapping it opens the preview.
class FileChip extends StatelessWidget {
  const FileChip({super.key, required this.name, required this.load, this.onDeleted});
  final String name;
  final Future<Uint8List> Function() load;
  final VoidCallback? onDeleted;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: name,
    child: InputChip(
      avatar: Icon(attachIcon(name), size: 16),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 240),
        child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      onPressed: () => showAttachment(context, name, load),
      onDeleted: onDeleted,
      deleteButtonTooltipMessage: '첨부 빼기',
    ),
  );
}

class PreviewUnavailable implements Exception {
  const PreviewUnavailable({this.pdf = false});
  final bool pdf;

  String get title => pdf ? 'PDF 문서' : '미리 볼 수 없는 파일입니다';
}

bool _isPdf(String name) => name.toLowerCase().endsWith('.pdf');

void inspectPreviewHead(String name, Uint8List head, int size) {
  final sniffed = sniffExtension(head.length > 64 ? head.sublist(0, 64) : head);
  if (sniffed == 'pdf') throw const PreviewUnavailable(pdf: true);
  var kind = attachKind(name);
  if (kind == AttachKind.other && sniffed != null) kind = attachKind('x.$sniffed');
  if (kind == AttachKind.video || kind == AttachKind.audio) {
    if (!_PlayerState.supported) throw const PreviewUnavailable();
  }
  if (kind != AttachKind.other) return;
  if (head.contains(0)) throw const PreviewUnavailable();
  // A chunk boundary may split the last UTF-8 character.
  var end = head.length;
  if (end < size && end > 0) {
    var start = end - 1;
    while (start > 0 && end - start < 4 && (head[start] & 0xc0) == 0x80) {
      start--;
    }
    final lead = head[start];
    final width = lead >= 0xf0 && lead <= 0xf4 ? 4
        : lead >= 0xe0 && lead <= 0xef ? 3
        : lead >= 0xc2 && lead <= 0xdf ? 2 : 1;
    if (end - start < width) end = start;
  }
  try {
    utf8.decode(Uint8List.sublistView(head, 0, end));
  } on FormatException {
    throw const PreviewUnavailable();
  }
}

Future<void> showAttachment(
  BuildContext context,
  String name,
  Future<Uint8List> Function() load, {
  Future<void> Function(BuildContext context)? openOutside,
  Future<void> Function(BuildContext context)? download,
  Future<File> Function(BuildContext context)? shareFile,
}) => showPanel(
  context,
  _Preview(name: name, load: load, openOutside: openOutside, download: download, shareFile: shareFile),
  width: 900,
  height: 700,
);

Future<void> savePreviewBytes(
  BuildContext? context,
  String name,
  Uint8List data, {
  NoticeStore? notices,
}) async {
  final noticeStore = notices ?? (context != null && context.mounted ? NoticeScope.maybeOf(context) : null);
  final saved = await Downloads.save(name, data);
  if (saved == null) {
    await Downloads.saveWithPicker(name, data);
  } else {
    final message = '${Downloads.folderName}에 저장했습니다 · ${saved.name}';
    if (context != null && context.mounted) {
      showToast(context, message);
      await Downloads.shareSaved(saved.contentUri);
    } else {
      noticeStore?.add(AppNotice(message, kind: NoticeKind.transfer));
    }
  }
}

class _Preview extends StatefulWidget {
  const _Preview({required this.name, required this.load, this.openOutside, this.download, this.shareFile});
  final String name;
  final Future<Uint8List> Function() load;

  final Future<void> Function(BuildContext context)? openOutside;

  /// Fetches the whole file to save, for one [load] refused as too large
  /// to preview ([FileTooLarge]).
  final Future<void> Function(BuildContext context)? download;

  final Future<File> Function(BuildContext context)? shareFile;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  late final Future<Uint8List> _original = widget.load();
  late final Future<Uint8List> _data = _loadPreview();

  Future<Uint8List> _loadPreview() async {
    if (_isPdf(widget.name)) throw const PreviewUnavailable(pdf: true);
    final kind = attachKind(widget.name);
    if ((kind == AttachKind.video || kind == AttachKind.audio) && !_PlayerState.supported) {
      throw const PreviewUnavailable();
    }
    return _original;
  }

  /// Writes the file to a temporary folder, for players and other apps.
  Future<File> _temp(Uint8List data) async {
    final dir = await Directory.systemTemp.createTemp('rcl-');
    // With the extension its content shows, so the other app knows it.
    final name = Downloads.safeName(uploadName(widget.name, data.length > 64 ? data.sublist(0, 64) : data));
    final f = File('${dir.path}/$name');
    await f.writeAsBytes(data);
    return f;
  }

  Future<void> _openOutside() async {
    final open = widget.openOutside;
    if (open != null) return open(context);
    final f = await _temp(await _original);
    await openExternal(f.path);
  }

  static bool get _canOpenOutside => !kIsWeb && (Os.isMacOS || Os.isWindows || Os.isLinux);

  static bool get _mobile => !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android);

  Future<void> _download() async {
    final download = widget.download;
    if (download != null) {
      Uint8List? data;
      try {
        data = await _data;
      } on PreviewUnavailable {
        // Fetch only after the user chooses to download.
      } on FileTooLarge {
        // Use the full download without the preview limit.
      }
      if (!mounted) return;
      if (data == null) return download(context);
      return savePreviewBytes(context, widget.name, data);
    }
    final data = await _original;
    if (mounted) await savePreviewBytes(context, widget.name, data);
  }

  Future<void> _share(BuildContext anchor, Uint8List? preview) async {
    final box = anchor.findRenderObject()! as RenderBox;
    final origin = box.localToGlobal(Offset.zero) & box.size;
    final shareFile = widget.shareFile;
    final file = preview != null || shareFile == null
        ? await _temp(preview ?? await _original)
        : await shareFile(context);
    try {
      if (!mounted) return;
      await SharePlus.instance.share(ShareParams(files: [XFile(file.path)], sharePositionOrigin: origin));
    } finally {
      await file.parent.delete(recursive: true);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _data,
    builder: (context, snap) {
      final tooLarge = snap.error is FileTooLarge;
      final unavailable = snap.error is PreviewUnavailable;
      final canDownload = snap.hasData || unavailable || (tooLarge && widget.download != null);
      return Scaffold(
        appBar: PanelHeader(
          title: widget.name,
          actions: [
            if (canDownload)
              IconBtn(icon: Icons.download_outlined, tooltip: '내려받기', onPressed: () => guard(context, _download)),
            if (_mobile && (snap.hasData || unavailable || (tooLarge && widget.shareFile != null)))
              Builder(builder: (anchor) => IconBtn(
                icon: Icons.share_outlined,
                tooltip: '공유',
                onPressed: () => guard(context, () => _share(anchor, snap.data)),
              )),
            if (_canOpenOutside)
              IconBtn(icon: Icons.open_in_new, tooltip: '다른 앱으로 열기', onPressed: () => guard(context, _openOutside)),
          ],
        ),
        body: Builder(
          builder: (context) {
            if (snap.error case FileTooLarge(:final size)) return _tooLarge(context, size, canDownload);
            if (snap.error case PreviewUnavailable(:final title, :final pdf)) {
              return EmptyState(
                icon: Icons.insert_drive_file_outlined,
                title: title,
                body: pdf ? '앱 안에서 미리 볼 수 없습니다' : null,
                action: pdf && _canOpenOutside ? _openOutsideButton(context) : _downloadButton(context),
              );
            }
            if (snap.hasError) return EmptyState(icon: Icons.error_outline, title: '불러오지 못했습니다', body: '${snap.error}');
            final data = snap.data;
            if (data == null) return const Center(child: CircularProgressIndicator());
            // The name's extension, or else what the content shows (a phone's
            // photo can come with none).
            final sniffed = sniffExtension(data.length > 64 ? data.sublist(0, 64) : data);
            var kind = attachKind(widget.name);
            if (kind == AttachKind.other && sniffed != null) kind = attachKind('x.$sniffed');
            if (kind == AttachKind.other && (sniffed == 'pdf' || widget.name.toLowerCase().endsWith('.pdf'))) {
              return _pdf(context, data);
            }
            return switch (kind) {
              AttachKind.image => InteractiveViewer(
                maxScale: 8,
                child: Center(
                  child: Image.memory(
                    data,
                    errorBuilder: (context, _, _) => _cannot(context, data, '이 기기에서 열 수 없는 이미지 형식입니다'),
                  ),
                ),
              ),
              AttachKind.video || AttachKind.audio => _Player(file: () => _temp(data), audio: kind == AttachKind.audio),
              AttachKind.other => _text(context, data),
            };
          },
        ),
      );
    },
  );

  /// A file over the server's preview limit, with a way to save it.
  Widget _tooLarge(BuildContext context, int size, bool canDownload) => EmptyState(
    icon: Icons.insert_drive_file_outlined,
    title: '미리 보기에는 너무 큰 파일입니다',
    body: formatSize(size),
    action: canDownload
        ? _downloadButton(context)
        : _canOpenOutside
        ? _openOutsideButton(context)
        : null,
  );

  Widget _openOutsideButton(BuildContext context, [String label = '다른 앱으로 열기']) => AsyncActionButton(
    action: () => guard(context, _openOutside),
    builder: (onPressed, loading) => FilledButton.icon(
      icon: loading
          ? Semantics(label: '처리 중', child: const Spinner(size: 16))
          : const Icon(Icons.open_in_new, size: 16),
      label: Text(label),
      onPressed: onPressed,
    ),
  );

  Widget _downloadButton(BuildContext context) => AsyncActionButton(
    action: () => guard(context, _download),
    builder: (onPressed, loading) => FilledButton.icon(
      icon: loading ? Semantics(label: '처리 중', child: const Spinner(size: 16)) : const Icon(Icons.download_outlined, size: 16),
      label: const Text('내려받기'),
      onPressed: onPressed,
    ),
  );

  /// What cannot be shown here, with a way to save it.
  Widget _cannot(BuildContext context, Uint8List data, String title) => EmptyState(
    icon: Icons.insert_drive_file_outlined,
    title: title,
    body: formatSize(data.length),
    action: _downloadButton(context),
  );

  /// A PDF opens in the system's viewer (Preview, the browser), which
  /// shows it better than a page here would.
  Widget _pdf(BuildContext context, Uint8List data) => EmptyState(
    icon: Icons.picture_as_pdf_outlined,
    title: 'PDF 문서',
    body: '${formatSize(data.length)}${_canOpenOutside ? '' : ' · 이 기기에서는 앱 안에서 볼 수 없습니다'}',
    action: _canOpenOutside
        ? _openOutsideButton(context, Os.isMacOS ? '미리보기에서 열기' : '열기')
        : _downloadButton(context),
  );

  Widget _text(BuildContext context, Uint8List data) {
    const limit = 512 << 10;
    final head = data.length > limit ? data.sublist(0, limit) : data;
    String? text;
    if (!head.contains(0)) {
      try {
        text = utf8.decode(head, allowMalformed: data.length > limit);
      } on FormatException {
        text = null;
      }
    }
    if (text == null) return _cannot(context, data, '미리 볼 수 없는 파일입니다');
    return Scrollbar(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        // The body's width is loose: without this, a file of short lines
        // shrinks the scroll view to the text, leaving the rest of the
        // screen unscrollable and the scrollbar beside the code.
        child: SizedBox(
          width: double.infinity,
          child: SelectableText(
            data.length > limit ? '$text\n\n… (앞 ${formatSize(limit)}만 표시)' : text,
            style: mono(context),
          ),
        ),
      ),
    );
  }
}

/// Plays a video or audio file where video_player works (macOS, iOS).
class _Player extends StatefulWidget {
  const _Player({required this.file, required this.audio});
  final Future<File> Function() file;
  final bool audio;

  @override
  State<_Player> createState() => _PlayerState();
}

class _PlayerState extends State<_Player> {
  VideoPlayerController? _c;
  Object? _error;

  static bool get supported => !kIsWeb && (Os.isMacOS || Os.isIOS || Os.isAndroid);

  @override
  void initState() {
    super.initState();
    if (supported) _open();
  }

  Future<void> _open() async {
    try {
      final c = VideoPlayerController.file(await widget.file());
      await c.initialize();
      if (!mounted) return await c.dispose();
      c.addListener(() => setState(() {}));
      setState(() => _c = c);
      await c.play();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    if (!supported) {
      return const EmptyState(
        icon: Icons.play_circle_outline,
        title: '이 기기에서는 앱 안에서 재생할 수 없습니다',
        body: '오른쪽 위 버튼으로 다른 앱에서 여세요.',
      );
    }
    if (_error != null) return EmptyState(icon: Icons.error_outline, title: '재생하지 못했습니다', body: '$_error');
    final c = _c;
    if (c == null) return const Center(child: CircularProgressIndicator());
    final v = c.value;
    return Column(
      children: [
        Expanded(
          child: widget.audio
              ? Center(child: Icon(Icons.audiotrack, size: 72, color: p.muted))
              : Center(
                  child: AspectRatio(aspectRatio: v.aspectRatio, child: VideoPlayer(c)),
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 16, 12),
          child: Row(
            children: [
              IconBtn(
                icon: v.isPlaying ? Icons.pause : Icons.play_arrow,
                tooltip: v.isPlaying ? '일시정지' : '재생',
                size: 20,
                onPressed: () => v.isPlaying ? c.pause() : c.play(),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: VideoProgressIndicator(
                  c,
                  allowScrubbing: true,
                  colors: VideoProgressColors(
                    playedColor: p.accent,
                    bufferedColor: p.border,
                    backgroundColor: p.panel2,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Text('${_time(v.position)} / ${_time(v.duration)}', style: TextStyle(fontSize: 12, color: p.muted)),
            ],
          ),
        ),
      ],
    );
  }
}

String _time(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

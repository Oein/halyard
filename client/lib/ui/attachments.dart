// Files attached to messages: thumbnails in the chat, and a preview that
// shows images, plays video and audio, and reads text files.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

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
  String get name => RegExp(r'^[0-9a-f]{8}-').hasMatch(id) ? id.substring(9) : id;
}

final _attachedLine = RegExp(r'\n*^Attached file: (.+)$', multiLine: true);

/// Splits the `Attached file: <path>` lines rcld appends off a prompt.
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
  final Future<Uint8List> Function(String path)? read;

  static AttachmentScope? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AttachmentScope>();

  @override
  bool updateShouldNotify(AttachmentScope old) => old.load != load || old.read != read;
}

/// The attachments of a sent message: image thumbnails and file chips.
class AttachmentStrip extends StatelessWidget {
  const AttachmentStrip(this.files, {super.key});
  final List<Attachment> files;

  @override
  Widget build(BuildContext context) {
    final load = AttachmentScope.of(context)?.load;
    if (load == null) return const SizedBox();
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final f in files)
          attachKind(f.name) == AttachKind.image
              ? FileThumb(name: f.name, cacheKey: 'attachment:${f.id}', load: () => load(f.id))
              : FileChip(name: f.name, load: () => load(f.id)),
      ],
    );
  }
}

/// An image as a thumbnail; tapping it opens the preview. The hover is a
/// translucent wash over the image, which would hide ink drawn under it.
class FileThumb extends StatefulWidget {
  const FileThumb({super.key, required this.name, required this.load, this.cacheKey});
  final String name;
  final Future<Uint8List> Function() load;

  /// Names the file across thumbnails ("attachment:<id>", "read:<path>"):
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

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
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
            constraints: const BoxConstraints(maxWidth: 240, maxHeight: 160, minWidth: 48, minHeight: 48),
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
                AsyncSnapshot(:final data?) => Image.memory(data, fit: BoxFit.contain, gaplessPlayback: true),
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

Future<void> showAttachment(BuildContext context, String name, Future<Uint8List> Function() load) =>
    showPanel(context, _Preview(name: name, load: load), width: 900, height: 700);

class _Preview extends StatefulWidget {
  const _Preview({required this.name, required this.load});
  final String name;
  final Future<Uint8List> Function() load;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  late final Future<Uint8List> _data = widget.load();

  /// Writes the file to a temporary folder, for players and other apps.
  Future<File> _temp(Uint8List data) async {
    final dir = await Directory.systemTemp.createTemp('rcl-');
    final f = File('${dir.path}/${widget.name}');
    await f.writeAsBytes(data);
    return f;
  }

  Future<void> _openOutside() async {
    final f = await _temp(await _data);
    await openExternal(f.path);
  }

  static bool get _canOpenOutside => !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PanelHeader(
        title: widget.name,
        actions: [
          if (_canOpenOutside)
            IconBtn(icon: Icons.open_in_new, tooltip: '다른 앱으로 열기', onPressed: () => guard(context, _openOutside)),
        ],
      ),
      body: FutureBuilder(
        future: _data,
        builder: (context, snap) {
          if (snap.hasError) return EmptyState(icon: Icons.error_outline, title: '불러오지 못했습니다', body: '${snap.error}');
          final data = snap.data;
          if (data == null) return const Center(child: CircularProgressIndicator());
          return switch (attachKind(widget.name)) {
            AttachKind.image => InteractiveViewer(maxScale: 8, child: Center(child: Image.memory(data))),
            AttachKind.video ||
            AttachKind.audio => _Player(file: () => _temp(data), audio: attachKind(widget.name) == AttachKind.audio),
            AttachKind.other => _text(context, data),
          };
        },
      ),
    );
  }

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
    if (text == null) {
      return EmptyState(
        icon: Icons.insert_drive_file_outlined,
        title: '미리 볼 수 없는 파일입니다',
        body: '${formatSize(data.length)}${_canOpenOutside ? ' · 오른쪽 위 버튼으로 다른 앱에서 열 수 있습니다' : ''}',
      );
    }
    return Scrollbar(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          data.length > limit ? '$text\n\n… (앞 ${formatSize(limit)}만 표시)' : text,
          style: mono(context),
        ),
      ),
    );
  }
}

String formatSize(int n) => n < 1024
    ? '$n B'
    : n < 1 << 20
    ? '${(n / 1024).toStringAsFixed(1)} KB'
    : '${(n / (1 << 20)).toStringAsFixed(1)} MB';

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

  static bool get supported => !kIsWeb && (Platform.isMacOS || Platform.isIOS || Platform.isAndroid);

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

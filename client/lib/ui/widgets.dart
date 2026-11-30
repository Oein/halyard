import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/transfer.dart';
import '../platform/ios_drop.dart';
import 'theme.dart';

bool get isMac => !kIsWeb && (Platform.isMacOS || Platform.isIOS);
bool get isDesktop => debugIsDesktop ?? (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux));

/// Tests set this to try the phone layout on a desktop.
@visibleForTesting
bool? debugIsDesktop;

/// Opens a file or URL with the system's default app (desktop only).
Future<void> openExternal(String target) async {
  if (Platform.isWindows) {
    // explorer mangles some URLs; this hands them to the default browser.
    await Process.run('rundll32', ['url.dll,FileProtocolHandler', target]);
  } else {
    await Process.run(Platform.isMacOS ? 'open' : 'xdg-open', [target]);
  }
}

/// "⌘" on Apple platforms, "Ctrl+" elsewhere.
String get modKey => isMac ? '⌘' : 'Ctrl+';

/// A session's state as a shape, so it reads without relying on color:
/// a spinner (working), "!" (needs you), a check (idle), a dashed ring
/// (stopped).
class StatusIcon extends StatelessWidget {
  const StatusIcon(this.state, {super.key, this.size = 12, this.agents = false});
  final String state;
  final double size;

  /// Idle with agents still running ([SessionInfo.agentsOnly]): a pulse,
  /// apart from the spinner of Claude's own turn.
  final bool agents;

  static String label(String state, {bool agents = false}) => switch (state) {
    SessionState.idle when agents => '에이전트 실행 중',
    SessionState.working => '작업 중',
    SessionState.waiting => '응답 필요',
    SessionState.idle => '대기',
    SessionState.starting => '시작 중',
    SessionState.fresh => '새 세션',
    _ => '멈춤',
  };

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget icon = CustomPaint(size: Size.square(size), painter: _StatusPainter(state, p));
    if (state == SessionState.working || state == SessionState.starting) {
      icon = _Spin(child: icon);
    } else if (state == SessionState.idle && agents) {
      icon = AgentsPulse(size: size);
    }
    final moving =
        state == SessionState.working || state == SessionState.starting || (state == SessionState.idle && agents);
    final box = SizedBox.square(dimension: size, child: icon);
    return Semantics(
      label: label(state, agents: agents),
      // Turning every frame: only this redraws, not the row or pane around it.
      child: moving ? RepaintBoundary(child: box) : box,
    );
  }
}

/// Agents at work while Claude itself is not: a dot with a ring that
/// breathes out from it, where Claude's own turn spins.
class AgentsPulse extends StatefulWidget {
  const AgentsPulse({super.key, this.size = 12, this.color});
  final double size;
  final Color? color;

  @override
  State<AgentsPulse> createState() => _AgentsPulseState();
}

class _AgentsPulseState extends State<AgentsPulse> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? Palette.of(context).accent;
    return RepaintBoundary(
      child: SizedBox.square(
        dimension: widget.size,
        child: CustomPaint(painter: _PulsePainter(_c, color)),
      ),
    );
  }
}

class _PulsePainter extends CustomPainter {
  // Repaints with the animation itself, without building anything.
  _PulsePainter(this.anim, this.color) : super(repaint: anim);
  final Animation<double> anim;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final t = anim.value;
    final s = size.width;
    final c = Offset(s / 2, s / 2);
    canvas.drawCircle(c, s * 0.2, Paint()..color = color);
    canvas.drawCircle(
      c,
      s * (0.22 + 0.26 * t),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = s * 0.1
        ..color = color.withValues(alpha: (1 - t) * 0.9),
    );
  }

  @override
  bool shouldRepaint(_PulsePainter old) => old.anim != anim || old.color != color;
}

class _Spin extends StatefulWidget {
  const _Spin({required this.child});
  final Widget child;
  @override
  State<_Spin> createState() => _SpinState();
}

class _SpinState extends State<_Spin> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100))..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(turns: _c, child: widget.child);
}

class _StatusPainter extends CustomPainter {
  _StatusPainter(this.state, this.p);
  final String state;
  final Palette p;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width;
    final c = Offset(s / 2, s / 2);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    switch (state) {
      case SessionState.working || SessionState.starting:
        stroke
          ..strokeWidth = s * 0.15
          ..color = p.accentSoft;
        canvas.drawCircle(c, s * 0.375, stroke);
        stroke.color = p.accent;
        canvas.drawArc(Rect.fromCircle(center: c, radius: s * 0.375), -math.pi / 2, math.pi / 2, false, stroke);
      case SessionState.waiting:
        canvas.drawCircle(c, s / 2, Paint()..color = p.amber);
        final ink = Paint()
          ..color = p.bg
          ..strokeWidth = s * 0.14
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(Offset(s / 2, s * 0.25), Offset(s / 2, s * 0.53), ink);
        canvas.drawCircle(Offset(s / 2, s * 0.73), s * 0.075, Paint()..color = p.bg);
      case SessionState.idle:
        stroke
          ..strokeWidth = s * 0.12
          ..color = p.green;
        canvas.drawCircle(c, s * 0.42, stroke);
        final path = Path()
          ..moveTo(s * 0.32, s * 0.51)
          ..lineTo(s * 0.45, s * 0.63)
          ..lineTo(s * 0.68, s * 0.38);
        canvas.drawPath(path, stroke..strokeJoin = StrokeJoin.round);
      default:
        stroke
          ..strokeWidth = s * 0.12
          ..color = p.idle;
        const dashes = 8;
        for (var i = 0; i < dashes; i++) {
          final a = i * 2 * math.pi / dashes;
          canvas.drawArc(Rect.fromCircle(center: c, radius: s * 0.375), a, math.pi / dashes, false, stroke);
        }
    }
  }

  @override
  bool shouldRepaint(_StatusPainter old) => old.state != state || old.p != p;
}

/// A small rounded label.
class Pill extends StatelessWidget {
  const Pill(this.text, {super.key, required this.color, this.background, this.icon, this.bold = true});
  final String text;
  final Color color;
  final Color? background;
  final Widget? icon;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 20,
      padding: const EdgeInsets.symmetric(horizontal: 7),
      decoration: BoxDecoration(
        color: background ?? color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[icon!, const SizedBox(width: 4)],
          Text(
            text,
            style: TextStyle(
              fontSize: 11,
              height: 1.2,
              color: color,
              fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

/// The red shield marking bypass mode.
class BypassMark extends StatelessWidget {
  const BypassMark({super.key, this.size = 12, this.color});
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '권한 건너뛰기(bypass) 모드',
      child: Icon(Icons.shield, size: size, color: color ?? Palette.of(context).red),
    );
  }
}

/// A keyboard shortcut hint.
class Kbd extends StatelessWidget {
  const Kbd(this.keys, {super.key, this.color});
  final String keys;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: (color ?? p.muted).withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(keys, style: mono(context, size: 10.5, color: color ?? p.muted)),
    );
  }
}

/// An uppercase section heading.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.color, this.trailing});
  final String text;
  final Color? color;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(color: color);
    return Row(
      children: [
        Expanded(child: Text(text, style: style)),
        ?trailing,
      ],
    );
  }
}

/// A compact icon button with a tooltip.
class IconBtn extends StatelessWidget {
  const IconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 16,
    this.color,
    this.mirrored = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  final Color? color;

  /// Flipped left to right, e.g. view_sidebar for a panel on the left.
  final bool mirrored;

  @override
  Widget build(BuildContext context) {
    // Small icons sit in dense rows and get the small box.
    final box = size < 16 ? smallControlHeight : controlHeight;
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Transform.flip(
        flipX: mirrored,
        child: Icon(icon, size: size, color: color),
      ),
      visualDensity: VisualDensity.standard,
      style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      constraints: BoxConstraints.tightFor(width: box, height: box),
      padding: EdgeInsets.zero,
    );
  }
}

String relativeTime(DateTime? t) {
  if (t == null) return '';
  final d = DateTime.now().difference(t);
  if (d.inSeconds < 60) return '방금';
  if (d.inMinutes < 60) return '${d.inMinutes}분';
  if (d.inHours < 24) return '${d.inHours}시간';
  if (d.inDays < 7) return '${d.inDays}일';
  return '${t.month}/${t.day}';
}

/// "5분 전", or a date for older times.
String ago(DateTime? t) {
  final r = relativeTime(t);
  return r.contains('/') || r == '방금' || r.isEmpty ? r : '$r 전';
}

/// A small notice: bottom-right on desktop, bottom on phones.
ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? showToast(
  BuildContext context,
  String text, {
  String? actionLabel,
  VoidCallback? onAction,
}) {
  if (!context.mounted) return null;
  final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
  return messenger.showSnackBar(
    SnackBar(
      content: Text(text),
      duration: const Duration(seconds: 5),
      // With an action Flutter keeps a snack bar until it is dismissed.
      persist: false,
      margin: _toastMargin(context),
      action: actionLabel == null ? null : SnackBarAction(label: actionLabel, onPressed: onAction ?? () {}),
    ),
  );
}

Future<void> showError(BuildContext context, Object e) async => showToast(context, e.toString());

EdgeInsets? _toastMargin(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  return isDesktop && width > 600 ? EdgeInsets.only(left: width - 400, right: 16, bottom: 16) : null;
}

/// Runs [run]; if it is still going after [after], shows [label] and the
/// progress it reports in a snack bar until it ends.
Future<T> withProgressToast<T>(
  BuildContext context,
  String label,
  Future<T> Function(void Function(double done) progress) run, {
  Duration after = const Duration(seconds: 1),
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final margin = _toastMargin(context);
  final done = ValueNotifier<double?>(null);
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? bar;
  var gone = false;
  final timer = Timer(after, () {
    bar = messenger?.showSnackBar(
      SnackBar(
        content: ProgressToast(label: label, done: done),
        duration: const Duration(days: 1),
        persist: true,
        margin: margin,
      ),
    );
    bar?.closed.whenComplete(() => gone = true);
  });
  try {
    return await run((v) => done.value = v);
  } finally {
    timer.cancel();
    // Another toast may already have pushed this one out.
    if (!gone) {
      try {
        bar?.close();
      } catch (_) {}
    }
  }
}

/// A snack bar's body: what is going on, and how far along it is.
class ProgressToast extends StatelessWidget {
  const ProgressToast({super.key, required this.label, required this.done});
  final String label;
  final ValueListenable<double?> done;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: done,
    builder: (context, v, _) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label, overflow: TextOverflow.ellipsis)),
            if (v != null) Text('${(v * 100).floor()}%'),
          ],
        ),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: v),
      ],
    ),
  );
}

/// Runs [action], reporting failures in a snack bar.
Future<T?> guard<T>(BuildContext context, Future<T> Function() action) async {
  try {
    return await action();
  } catch (e) {
    if (context.mounted) await showError(context, e);
    return null;
  }
}

Future<String?> promptText(
  BuildContext context, {
  required String title,
  String? initial,
  String? label,
  String? hint,
  String confirm = '확인',
}) {
  final ctl = TextEditingController(text: initial);
  return showAppDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title, style: Theme.of(context).textTheme.titleMedium),
      content: SizedBox(
        width: 380,
        child: TextField(
          controller: ctl,
          autofocus: true,
          decoration: InputDecoration(labelText: label, hintText: hint),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(onPressed: () => Navigator.pop(context, ctl.text.trim()), child: Text(confirm)),
      ],
    ),
  );
}

Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String body,
  String confirm = '확인',
  bool destructive = false,
}) async {
  final r = await showAppDialog<bool>(
    context: context,
    builder: (context) {
      final p = Palette.of(context);
      return AlertDialog(
        title: Text(title, style: Theme.of(context).textTheme.titleMedium),
        content: SizedBox(width: 380, child: Text(body)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('취소')),
          FilledButton(
            style: destructive ? FilledButton.styleFrom(backgroundColor: p.red, foregroundColor: p.onAccent) : null,
            onPressed: () => Navigator.pop(context, true),
            child: Text(confirm),
          ),
        ],
      );
    },
  );
  return r ?? false;
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, this.body, this.action});
  final IconData icon;
  final String title;
  final String? body;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 36, color: p.idle),
            const SizedBox(height: 12),
            Text(title, style: t.titleMedium, textAlign: TextAlign.center),
            if (body != null) ...[
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Text(
                  body!,
                  style: t.bodyMedium?.copyWith(color: p.muted),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 16), action!],
          ],
        ),
      ),
    );
  }
}

/// Takes files dragged in from Finder or Explorer, showing [label] over
/// [child] while they hover. Folders are left out. Only while its page is
/// on top: a drop lands on every target under the pointer, covered or not.
class FileDropZone extends StatefulWidget {
  const FileDropZone({super.key, required this.child, required this.onFiles, required this.label, this.onFolders});
  final Widget child;
  final void Function(List<UploadSource> files) onFiles;

  /// Takes dropped folders' paths; without it folders are left out.
  final void Function(List<String> paths)? onFolders;
  final String label;

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  bool _over = false;

  // iOS: drops come through the app's own view (IosDrop).
  VoidCallback? _unregister;
  bool _active() => mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && Platform.isIOS) {
      _unregister = IosDrop.register(
        (paths) => widget.onFiles([for (final path in paths) UploadSource.file(path)]),
        _active,
      );
    }
  }

  @override
  void dispose() {
    _unregister?.call();
    super.dispose();
  }

  void _done(DropDoneDetails d) {
    setState(() => _over = false);
    // macOS says which items are folders; elsewhere they come as files.
    bool isDir(DropItem f) => f is DropItemDirectory || (f.path.isNotEmpty && FileSystemEntity.isDirectorySync(f.path));
    final files = [
      for (final f in d.files)
        if (!isDir(f)) UploadSource(f.name, f.length, f.openRead),
    ];
    final folders = [
      for (final f in d.files)
        if (isDir(f)) f.path,
    ];
    if (folders.isNotEmpty) {
      final take = widget.onFolders;
      take == null ? showToast(context, '폴더는 올릴 수 없어 뺐습니다') : take(folders);
    }
    if (files.isNotEmpty) widget.onFiles(files);
  }

  Widget _overlay(BuildContext context) {
    final p = Palette.of(context);
    return Positioned.fill(
      child: IgnorePointer(
        child: Container(
          margin: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: p.accentSoft.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.accent, width: 2),
          ),
          alignment: Alignment.center,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.file_download_outlined, color: p.accent),
              const SizedBox(width: 8),
              Text(
                widget.label,
                style: TextStyle(color: p.accent, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb && Platform.isIOS) {
      return ValueListenableBuilder<bool>(
        valueListenable: IosDrop.hovering,
        builder: (context, over, child) =>
            Stack(children: [child!, if (over && IosDrop.isTarget(_active)) _overlay(context)]),
        child: widget.child,
      );
    }
    if (!isDesktop) return widget.child;
    return DropTarget(
      enable: ModalRoute.of(context)?.isCurrent ?? true,
      onDragEntered: (_) => setState(() => _over = true),
      onDragExited: (_) => setState(() => _over = false),
      onDragDone: _done,
      child: Stack(children: [widget.child, if (_over) _overlay(context)]),
    );
  }
}

/// A row that does something when clicked, and looks it on hover: a
/// clear background, the pointer, a chevron at its end and, after a
/// moment, [tooltip] saying what a click does.
class HoverTile extends StatefulWidget {
  const HoverTile({
    super.key,
    required this.child,
    required this.onTap,
    this.tooltip,
    this.onLongPress,
    this.chevron = true,
  });
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final String? tooltip;

  /// Shows the chevron on hover (off where the row has buttons of its own
  /// at its end).
  final bool chevron;

  @override
  State<HoverTile> createState() => _HoverTileState();
}

class _HoverTileState extends State<HoverTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget tile = MouseRegion(
      cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Material(
        color: _hover && widget.onTap != null ? p.text.withValues(alpha: 0.07) : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          borderRadius: BorderRadius.circular(6),
          hoverColor: Colors.transparent,
          child: Row(
            children: [
              Expanded(child: widget.child),
              if (widget.chevron && widget.onTap != null)
                AnimatedOpacity(
                  opacity: _hover ? 1 : 0,
                  duration: const Duration(milliseconds: 120),
                  child: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(Icons.chevron_right, size: 16, color: p.muted),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      tile = Tooltip(message: widget.tooltip!, waitDuration: const Duration(milliseconds: 500), child: tile);
    }
    return tile;
  }
}

/// Picks files to upload. On an iPhone or iPad, first asks where from: the
/// photo library or Files (the document picker shows no photos).
Future<List<UploadSource>> pickUploads(BuildContext context) async {
  var type = FileType.any;
  if (!kIsWeb && Platform.isIOS) {
    final from = await showModalBottomSheet<FileType>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('사진 보관함'),
              subtitle: const Text('사진과 동영상'),
              onTap: () => Navigator.pop(context, FileType.media),
            ),
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('파일'),
              subtitle: const Text('파일 앱과 iCloud Drive'),
              onTap: () => Navigator.pop(context, FileType.any),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (from == null) return const [];
    type = from;
  }
  final files = await FilePicker.pickFiles(type: type);
  return [for (final f in files) UploadSource(f.name, () async => await f.length() ?? 0, f.readAsByteStream)];
}

/// Which [ClampedColumn]s are opened in full, by id: the same everywhere.
final _clampOpen = <String, bool>{};

/// A list that shows its first [visible] rows, the next one fading out,
/// and a "더 보기" under them; opened, it shows all with "접기" at its foot.
/// A list that is short enough shows as it is.
class ClampedColumn extends StatefulWidget {
  const ClampedColumn({super.key, required this.id, required this.children, this.visible = 4});
  final String id;
  final List<Widget> children;
  final int visible;

  @override
  State<ClampedColumn> createState() => _ClampedColumnState();
}

class _ClampedColumnState extends State<ClampedColumn> {
  ScrollableState? _scrollable;
  ScrollPosition? _position;

  /// Opened and running past the bottom of what scrolls it: where, in the
  /// list, its fold button floats (at that bottom), or null.
  double? _floatAt;

  static const _buttonHeight = 26.0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scrollable = Scrollable.maybeOf(context);
    final position = _scrollable?.position;
    if (position != _position) {
      _position?.removeListener(_place);
      _position = position?..addListener(_place);
    }
  }

  @override
  void dispose() {
    _position?.removeListener(_place);
    super.dispose();
  }

  /// Floats the fold button at the bottom of the view while the opened
  /// list goes on below it and its top is in view.
  void _place() {
    if (!mounted) return;
    double? at;
    final box = context.findRenderObject() as RenderBox?;
    final view = _scrollable?.context.findRenderObject() as RenderBox?;
    if ((_clampOpen[widget.id] ?? false) &&
        box != null &&
        view != null &&
        box.attached &&
        view.attached &&
        box.hasSize) {
      final top = box.localToGlobal(Offset.zero, ancestor: view).dy;
      final bottom = top + box.size.height;
      final viewBottom = view.size.height;
      // The list's own button is out of sight below, and enough of the
      // list is in sight for a button over it to make sense.
      if (bottom > viewBottom && top < viewBottom - _buttonHeight * 2) {
        at = viewBottom - top - _buttonHeight - 6;
      }
    }
    if (at != _floatAt) setState(() => _floatAt = at);
  }

  void _close() {
    setState(() {
      _clampOpen[widget.id] = false;
      _floatAt = null;
    });
    // Folded, the list's top may be above the view: bring it back.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      final view = _scrollable?.context.findRenderObject() as RenderBox?;
      if (box == null || view == null || !box.attached || !view.attached) return;
      if (box.localToGlobal(Offset.zero, ancestor: view).dy < 0) {
        Scrollable.ensureVisible(context, duration: const Duration(milliseconds: 160));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.children;
    // The faded row and the button cost more than one row would.
    if (rows.length <= widget.visible + 1) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
    }
    final open = _clampOpen[widget.id] ?? false;
    void toggle() {
      if (open) return _close();
      setState(() => _clampOpen[widget.id] = true);
    }

    final hidden = rows.length - widget.visible;
    final list = AnimatedSize(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      alignment: Alignment.topCenter,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: open
            ? [...rows, _MoreButton(label: '접기', up: true, onTap: toggle)]
            : [
                ...rows.take(widget.visible),
                IgnorePointer(
                  child: ShaderMask(
                    blendMode: BlendMode.dstIn,
                    shaderCallback: (r) => const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.white, Color(0x00FFFFFF)],
                      stops: [0.05, 1],
                    ).createShader(r),
                    child: rows[widget.visible],
                  ),
                ),
                _MoreButton(label: '$hidden개 더 보기', up: false, onTap: toggle),
              ],
      ),
    );
    if (!open) return list;
    // Its height changes as it opens and as its rows do: the button is
    // placed again each time (a change of place only rebuilds).
    final sized = NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _place());
        return true;
      },
      child: SizeChangedLayoutNotifier(child: list),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _place());
    final at = _floatAt;
    // The same tree with the button or without, so the rows stay as they are.
    return Stack(
      clipBehavior: Clip.none,
      children: [
        sized,
        if (at != null)
          Positioned(
            top: at,
            left: 0,
            right: 0,
            child: Center(
              child: _MoreButton(label: '접기', up: true, onTap: _close, floating: true),
            ),
          ),
      ],
    );
  }
}

class _MoreButton extends StatefulWidget {
  const _MoreButton({required this.label, required this.up, required this.onTap, this.floating = false});
  final String label;
  final bool up;
  final VoidCallback onTap;

  /// Over the list at the bottom of the view: a pill that reads over rows.
  final bool floating;

  @override
  State<_MoreButton> createState() => _MoreButtonState();
}

class _MoreButtonState extends State<_MoreButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final color = _hover ? p.text : p.muted;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          margin: widget.floating ? null : const EdgeInsets.only(top: 2),
          padding: widget.floating
              ? const EdgeInsets.symmetric(vertical: 4, horizontal: 12)
              : const EdgeInsets.symmetric(vertical: 4),
          decoration: widget.floating
              ? BoxDecoration(
                  color: _hover ? p.panel2 : p.panel,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: p.border),
                  boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 8, offset: Offset(0, 2))],
                )
              : BoxDecoration(
                  color: _hover ? p.text.withValues(alpha: 0.06) : null,
                  borderRadius: BorderRadius.circular(6),
                ),
          child: Row(
            mainAxisSize: widget.floating ? MainAxisSize.min : MainAxisSize.max,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(widget.up ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down, size: 15, color: color),
              const SizedBox(width: 3),
              Text(widget.label, style: TextStyle(fontSize: 11.5, color: color)),
            ],
          ),
        ),
      ),
    );
  }
}

/// How dialogs and panels come and go: a fade with a slight rise from a
/// little smaller, eased out coming and in going (a dialog's route takes
/// one duration both ways).
const dialogAnimation = AnimationStyle(
  duration: Duration(milliseconds: 180),
  curve: Curves.easeOutCubic,
  reverseCurve: Curves.easeInCubic,
);

/// [showDialog] with the app's motion ([dialogAnimation], [PopIn]).
Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
}) => showDialog<T>(
  context: context,
  barrierDismissible: barrierDismissible,
  barrierColor: barrierColor,
  animationStyle: dialogAnimation,
  builder: (context) => PopIn(child: builder(context)),
);

/// Scales its route's content up from 96% as the route comes in (the
/// route fades it), back down as it goes.
class PopIn extends StatelessWidget {
  const PopIn({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final anim = ModalRoute.of(context)?.animation;
    if (anim == null) return child;
    return ScaleTransition(
      scale: Tween(
        begin: 0.96,
        end: 1.0,
      ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic)),
      child: child,
    );
  }
}

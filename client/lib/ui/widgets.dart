import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../core/models.dart';
import '../core/transfer.dart';
import '../platform/background_transfer.dart';
import '../platform/ios_drop.dart';
import '../state/notices.dart';
import 'theme.dart';
import '../platform/os.dart';

bool get isMac => Os.macKeys || Os.isIOS;
bool get isDesktop => debugIsDesktop ?? (!kIsWeb && (Os.isMacOS || Os.isWindows || Os.isLinux));

/// Tests set this to try the phone layout on a desktop.
@visibleForTesting
bool? debugIsDesktop;

/// Opens a file or URL with the system's default app (desktop only).
Future<void> openExternal(String target) async {
  if (Os.isWindows) {
    // explorer mangles some URLs; this hands them to the default browser.
    await Process.run('rundll32', ['url.dll,FileProtocolHandler', target]);
  } else {
    await Process.run(Os.isMacOS ? 'open' : 'xdg-open', [target]);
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
    final animate = !MediaQuery.disableAnimationsOf(context);
    if (animate && (state == SessionState.working || state == SessionState.starting)) {
      icon = _Spin(child: icon);
    } else if (state == SessionState.idle && agents) {
      icon = AgentsPulse(size: size);
    }
    final moving = animate &&
        (state == SessionState.working || state == SessionState.starting || (state == SessionState.idle && agents));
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
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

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

/// A small rounded label. With [onTap] it is a button: its fill lives on
/// a [Material], so the hover and press ink show over it.
class Pill extends StatelessWidget {
  const Pill(
    this.text, {
    super.key,
    required this.color,
    this.background,
    this.icon,
    this.bold = true,
    this.onTap,
    this.tooltip,
  });
  final String text;
  final Color color;
  final Color? background;
  final Widget? icon;
  final bool bold;
  final VoidCallback? onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final fill = background ?? color.withValues(alpha: 0.12);
    // Short pills keep their width; a long label ends in "…" at the width
    // it is given (a Wrap's line, a Flexible's share). The finite cap lets
    // a pill in an unbounded Row take its own width, as before.
    final label = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 4096),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[icon!, const SizedBox(width: 4)],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                height: 1.2,
                color: color,
                fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
    Widget pill;
    if (onTap == null) {
      pill = Container(
        height: 20,
        padding: const EdgeInsets.symmetric(horizontal: 7),
        decoration: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(10)),
        child: label,
      );
    } else {
      pill = Material(
        color: fill,
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          hoverColor: color.withValues(alpha: 0.10),
          highlightColor: color.withValues(alpha: 0.16),
          mouseCursor: SystemMouseCursors.click,
          child: Container(height: 20, padding: const EdgeInsets.symmetric(horizontal: 7), child: label),
        ),
      );
    }
    if (tooltip != null) {
      pill = Tooltip(message: tooltip!, child: pill);
    } else if (text.length > 32) {
      // It may be cut short: the whole label on hover or a long press.
      pill = Tooltip(message: text, waitDuration: rowTooltipWait, child: pill);
    }
    return pill;
  }
}

/// A small spinner: something is under way. One that stands in for a
/// button takes the button's box.
class Spinner extends StatelessWidget {
  const Spinner({super.key, this.size = 11, this.color});
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: MediaQuery.disableAnimationsOf(context)
        ? Icon(Icons.more_horiz, size: size, color: color ?? Palette.of(context).accent, semanticLabel: '처리 중')
        : CircularProgressIndicator(strokeWidth: 1.5, color: color ?? Palette.of(context).accent),
  );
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

/// Keeps an asynchronous action disabled until its future settles.
class AsyncActionButton extends StatefulWidget {
  const AsyncActionButton({super.key, required this.action, required this.builder});

  final Future<void> Function()? action;
  final Widget Function(VoidCallback? onPressed, bool loading) builder;

  @override
  State<AsyncActionButton> createState() => _AsyncActionButtonState();
}

class _AsyncActionButtonState extends State<AsyncActionButton> {
  bool _loading = false;

  Future<void> _run() async {
    final action = widget.action;
    if (_loading || action == null) return;
    setState(() => _loading = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(_loading || widget.action == null ? null : _run, _loading);
}

/// A compact icon button with a tooltip.
class IconBtn extends StatelessWidget {
  const IconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 16,
    this.boxSize,
    this.color,
    this.mirrored = false,
    this.loading = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  final double? boxSize;
  final Color? color;
  final bool loading;

  /// Flipped left to right, e.g. view_sidebar for a panel on the left.
  final bool mirrored;

  @override
  Widget build(BuildContext context) {
    // Small icons sit in dense rows and get the small box.
    final box = boxSize ?? (size < 16 ? smallControlHeight : controlHeight);
    return IconButton(
      tooltip: tooltip,
      onPressed: loading ? null : onPressed,
      icon: loading
          ? Semantics(label: '처리 중', child: Spinner(size: size))
          : Transform.flip(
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

/// A small notice. In the app it shows at the top of the screen for a
/// moment (top-right on desktop), clear of the composer, and is kept in the
/// notification center; without one it is a snack bar at the bottom.
ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? showToast(
  BuildContext context,
  String text, {
  String? actionLabel,
  VoidCallback? onAction,
}) {
  if (!context.mounted) return null;
  if (NoticeScope.maybeOf(context) case final notices?) {
    notices.add(AppNotice(text, actionLabel: actionLabel, onAction: onAction));
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay != null) {
      late final TopToast toast;
      toast = TopToast.show(
        overlay,
        Row(
          children: [
            Expanded(child: Text(text, maxLines: isDesktop ? 4 : 3, overflow: TextOverflow.ellipsis)),
            if (actionLabel != null)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: TextButton(
                  onPressed: () {
                    toast.close();
                    onAction?.call();
                  },
                  child: Text(actionLabel),
                ),
              ),
          ],
        ),
        stay: _toastStay,
      );
    }
    return null;
  }
  final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
  // A few lines at most: a long error (a command's whole output) would
  // fill the screen and push the action off it. Cut short, the rest is a
  // tap away in a dialog, unless the caller has an action of its own.
  final lines = isDesktop ? 4 : 3;
  final margin = _toastMargin(context);
  final long = '\n'.allMatches(text).length >= lines || _toastOverflows(context, text, lines, margin);
  final SnackBarAction? action;
  if (actionLabel != null) {
    action = SnackBarAction(label: actionLabel, onPressed: onAction ?? () {});
  } else if (long) {
    final root = Navigator.maybeOf(context, rootNavigator: true)?.context;
    action = root == null
        ? null
        : SnackBarAction(
            label: '자세히',
            onPressed: () => showTextDialog(root, title: '알림', text: text),
          );
  } else {
    action = null;
  }
  return messenger.showSnackBar(
    SnackBar(
      content: Text(text, maxLines: lines, overflow: TextOverflow.ellipsis),
      duration: const Duration(seconds: 5),
      // With an action Flutter keeps a snack bar until it is dismissed.
      persist: false,
      margin: margin,
      action: action,
    ),
  );
}

/// A long text in full: scrolling, selectable, with a copy button (a toast
/// that was cut short).
Future<void> showTextDialog(BuildContext context, {required String title, required String text}) {
  return showAppDialog<void>(
    context: context,
    builder: (context) {
      final size = MediaQuery.sizeOf(context);
      return AlertDialog(
        titlePadding: dialogTitlePadding(context),
        contentPadding: dialogContentPadding(context),
        title: Text(title, style: Theme.of(context).textTheme.titleMedium),
        content: SizedBox(
          width: 520,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: size.height * 0.6),
            child: SingleChildScrollView(child: SelectableText(text, style: mono(context, size: 12))),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(context);
            },
            child: const Text('복사'),
          ),
          FilledButton(autofocus: true, onPressed: () => Navigator.pop(context), child: const Text('닫기')),
        ],
      );
    },
  );
}

Future<void> showError(BuildContext context, Object e) async => showToast(context, e.toString());

/// Whether [text] runs past [lines] in a toast, measured at the width the
/// toast's text gets beside an action (a Korean message passes four lines
/// at well under a hundred characters).
bool _toastOverflows(BuildContext context, String text, int lines, EdgeInsets? margin) {
  final theme = Theme.of(context);
  final style = theme.textTheme.bodyMedium?.merge(theme.snackBarTheme.contentTextStyle);
  // The default floating margin (15 a side), the content's padding and room
  // for an action button.
  final outer = margin?.horizontal ?? 30;
  final width = MediaQuery.sizeOf(context).width - outer - 32 - 88;
  if (width <= 0) return true;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: lines,
    textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: width);
  final over = painter.didExceedMaxLines;
  painter.dispose();
  return over;
}

EdgeInsets? _toastMargin(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  return isDesktop && width > 600 ? EdgeInsets.only(left: width - 400, right: 16, bottom: 16) : null;
}

/// How long a toast stays up where a notification center keeps what it said.
const _toastStay = Duration(seconds: 3);

/// Runs [run]; if it is still going after [after], shows [label] and the
/// progress it reports in a toast at the top of the screen, clear of the
/// composer. Where there is a notification center the toast leaves after a
/// moment and the progress stays there until the run ends; elsewhere the
/// toast stays up until then.
Future<T> withProgressToast<T>(
  BuildContext context,
  String label,
  Future<T> Function(void Function(TransferProgress at) progress) run, {
  Duration after = const Duration(seconds: 1),
  String? backgroundDownload,
}) async {
  final notices = context.mounted ? NoticeScope.maybeOf(context) : null;
  final overlay = context.mounted ? Overlay.maybeOf(context, rootOverlay: true) : null;
  final done = ValueNotifier<TransferProgress?>(null);
  final key = Object();
  AppNotice? notice;
  TopToast? toast;
  final transfer = backgroundDownload == null ? null : BackgroundTransfer.start(label);
  var completed = false;
  if (backgroundDownload != null && notices != null) {
    notices.add(notice = AppNotice(label, progress: done, kind: NoticeKind.transfer), key: key);
  }
  final timer = Timer(after, () {
    if (notices != null && notice == null) notices.add(notice = AppNotice(label, progress: done), key: key);
    if (overlay != null && overlay.mounted) {
      toast = TopToast.show(
        overlay,
        ProgressToast(label: label, done: done),
        stay: notices == null ? null : _toastStay,
      );
    }
  });
  try {
    final value = await run((v) {
      done.value = v;
      transfer?.update(v);
    });
    completed = true;
    return value;
  } catch (error) {
    if (backgroundDownload != null && !context.mounted) {
      notices?.add(AppNotice('$label\n$error', kind: NoticeKind.error));
    }
    rethrow;
  } finally {
    unawaited(transfer?.end(
      title: backgroundDownload,
      body: completed ? '내려받았습니다' : '내려받지 못했습니다',
      notifyInForeground: true,
    ));
    timer.cancel();
    toast?.close();
    // What came of it is the caller's to tell; the progress is over.
    final shown = notice;
    if (shown != null) notices?.remove(key, only: shown);
  }
}

/// A toast's body: what is going on, how far along it is, and at what
/// speed.
class ProgressToast extends StatelessWidget {
  const ProgressToast({super.key, required this.label, required this.done});
  final String label;
  final ValueListenable<TransferProgress?> done;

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
            if (v?.fraction case final part?) Text('${(part * 100).floor()}%'),
          ],
        ),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: v?.fraction),
        if (v != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Opacity(opacity: 0.75, child: TransferFigures(v)),
          ),
      ],
    ),
  );
}

/// A transfer's sizes and speed in small figures that keep their width as
/// they count.
class TransferFigures extends StatelessWidget {
  const TransferFigures(this.at, {super.key, this.color});
  final TransferProgress? at;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    at?.label ?? '',
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(fontSize: 12, color: color, fontFeatures: const [FontFeature.tabularFigures()]),
  );
}

/// A notice at the top of the screen, under the header: a snack bar at the
/// bottom of a phone lies over the composer for as long as it is up. One at
/// a time; a tap sends it away.
class TopToast {
  TopToast._();

  static TopToast? _showing;

  final _view = GlobalKey<_TopToastViewState>();
  late final OverlayEntry _entry;
  bool _gone = false;

  /// Shows [content] in [overlay] until [close], or for [stay] if given.
  static TopToast show(OverlayState overlay, Widget content, {Duration? stay}) {
    _showing?.close();
    final toast = TopToast._();
    toast._entry = OverlayEntry(
      builder: (context) => _TopToastView(key: toast._view, stay: stay, onGone: toast._remove, child: content),
    );
    overlay.insert(toast._entry);
    return _showing = toast;
  }

  /// Sends away the one that is up, if any: what it says is on screen
  /// another way (the notification center was opened).
  static void dismiss() => _showing?.close();

  /// Slides it away, if it is still up.
  void close() {
    final view = _view.currentState;
    view == null ? _remove() : view.leave();
  }

  void _remove() {
    if (_gone) return;
    _gone = true;
    if (identical(_showing, this)) _showing = null;
    _entry.remove();
    _entry.dispose();
  }
}

class _TopToastView extends StatefulWidget {
  const _TopToastView({super.key, required this.stay, required this.onGone, required this.child});
  final Duration? stay;
  final VoidCallback onGone;
  final Widget child;

  @override
  State<_TopToastView> createState() => _TopToastViewState();
}

class _TopToastViewState extends State<_TopToastView> with SingleTickerProviderStateMixin {
  late final _ctl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    reverseDuration: const Duration(milliseconds: 160),
  );
  Timer? _timer;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    _ctl
      ..addStatusListener((status) {
        if (_leaving && status == AnimationStatus.dismissed) widget.onGone();
      })
      ..forward();
    if (widget.stay case final stay?) _timer = Timer(stay, leave);
  }

  /// Slides back up towards the header, then takes itself out.
  void leave() {
    if (_leaving) return;
    _leaving = true;
    _timer?.cancel();
    _ctl.reverse();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final wide = isDesktop && mq.size.width > 600;
    final bar = Theme.of(context).snackBarTheme;
    final motion = CurvedAnimation(parent: _ctl, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
    return Positioned(
      // Under the header (a phone's app bar, a desktop panel's), whose
      // buttons stay in reach.
      top: mq.padding.top + (isDesktop ? 52 : kToolbarHeight) + 8,
      left: wide ? null : 12,
      right: wide ? 16 : 12,
      width: wide ? 384 : null,
      child: FadeTransition(
        opacity: motion,
        child: SlideTransition(
          position: Tween(begin: const Offset(0, -0.5), end: Offset.zero).animate(motion),
          child: Semantics(
            container: true,
            liveRegion: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: leave,
              child: Material(
                color: bar.backgroundColor,
                shape: bar.shape,
                elevation: 6,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: DefaultTextStyle.merge(style: bar.contentTextStyle, child: widget.child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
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
      titlePadding: dialogTitlePadding(context),
      contentPadding: dialogContentPadding(context),
      title: DialogTitle(title),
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
        // A tall title or body scrolls; the buttons stay below it.
        scrollable: true,
        titlePadding: dialogTitlePadding(context),
        contentPadding: dialogContentPadding(context),
        title: DialogTitle(title),
        content: SizedBox(width: 380, child: Text(body)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('취소')),
          FilledButton(
            // Focused from the start: Enter presses it (Esc cancels).
            autofocus: true,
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

  /// A body longer than this (a stack trace, a command's output) shows its
  /// first lines and a "더 보기".
  static const _bodyLines = 6;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = Theme.of(context).textTheme;
    final bodyStyle = t.bodyMedium?.copyWith(color: p.muted);
    final text = body;
    final long = text != null && (text.length > 400 || '\n'.allMatches(text).length >= _bodyLines);
    return LayoutBuilder(
      builder: (context, box) {
        // A short pane (a landscape phone with the keyboard up, a stacked
        // split): no icon and less room around, so the action still fits.
        final tight = box.maxHeight < 200;
        final content = Padding(
          padding: tight ? const EdgeInsets.symmetric(horizontal: 16, vertical: 8) : const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!tight) ...[Icon(icon, size: 36, color: p.idle), const SizedBox(height: 12)],
              Text(title, style: t.titleMedium, textAlign: TextAlign.center),
              if (text != null) ...[
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: long
                      ? ClampedText(text, style: bodyStyle, maxLines: _bodyLines, textAlign: TextAlign.center)
                      : Text(text, style: bodyStyle, textAlign: TextAlign.center),
                ),
              ],
              if (action != null) ...[SizedBox(height: tight ? 8 : 16), action!],
            ],
          ),
        );
        if (!box.maxHeight.isFinite) return Center(child: content);
        // Centred while it fits; past that it scrolls, starting from its
        // end so the action is in reach.
        return SingleChildScrollView(
          primary: false,
          reverse: true,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight),
            child: Center(child: content),
          ),
        );
      },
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
    if (!kIsWeb && Os.isIOS) {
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
          // The page dimmed under a dashed-looking frame, and the label on
          // the accent itself: accent text on the accent's soft tint read
          // poorly in several themes.
          decoration: BoxDecoration(
            color: p.bg.withValues(alpha: 0.82),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.accent, width: 2),
          ),
          alignment: Alignment.center,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(20)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.file_download_outlined, color: p.onAccent, size: 18),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    widget.label,
                    style: TextStyle(color: p.onAccent, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb && Os.isIOS) {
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

/// A row that does something when clicked, and looks it on hover: the
/// translucent [Palette.hover] laid over its own fill, the pointer, a
/// chevron at its end and, after a moment, [tooltip] saying what a click
/// does. The generic row: sidebar sessions and projects, shell rows and
/// tabs, palette rows (with [chevron] off where the row has buttons at its
/// end).
class HoverTile extends StatefulWidget {
  const HoverTile({
    super.key,
    required this.child,
    required this.onTap,
    this.tooltip,
    this.onLongPress,
    this.onSecondaryTapUp,
    this.chevron = true,
    this.selected = false,
    this.fill,
    this.hoverColor,
    this.height,
    this.padding = EdgeInsets.zero,
    this.radius = rowRadius,
  });
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureTapUpCallback? onSecondaryTapUp;
  final String? tooltip;

  /// Shows the chevron on hover (off where the row has buttons of its own
  /// at its end).
  final bool chevron;

  /// The selected or current row: a [Palette.select] fill.
  final bool selected;

  /// The row's own colour (e.g. accentSoft for a picked row, amberSoft);
  /// wins over [selected]. The hover is laid over it.
  final Color? fill;

  /// The hover overlay, [Palette.hover] by default. Transparent only for a
  /// row that shows its state some other way.
  final Color? hoverColor;
  final double? height;
  final EdgeInsetsGeometry padding;
  final BorderRadius radius;

  @override
  State<HoverTile> createState() => _HoverTileState();
}

class _HoverTileState extends State<HoverTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    Widget tile = Material(
      color: widget.fill ?? (widget.selected ? p.select : Colors.transparent),
      borderRadius: widget.radius,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onSecondaryTapUp: widget.onSecondaryTapUp,
        onHover: (h) => setState(() => _hover = h),
        borderRadius: widget.radius,
        hoverColor: widget.hoverColor ?? p.hover,
        highlightColor: p.pressed,
        mouseCursor: widget.onTap == null ? null : SystemMouseCursors.click,
        child: SizedBox(
          height: widget.height,
          child: Padding(
            padding: widget.padding,
            child: Row(
              children: [
                Expanded(child: widget.child),
                if (widget.chevron && widget.onTap != null)
                  AnimatedOpacity(
                    opacity: _hover ? 1 : 0,
                    duration: foldDuration,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Icon(Icons.chevron_right, size: 16, color: p.muted),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (widget.tooltip != null) {
      tile = Tooltip(message: widget.tooltip!, waitDuration: rowTooltipWait, child: tile);
    }
    return tile;
  }
}

/// The fold glyph: a chevron pointing right when folded and down when
/// open, turning between them.
class FoldChevron extends StatelessWidget {
  const FoldChevron({super.key, required this.open, this.color, this.size = 14});
  final bool open;
  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
    turns: open ? 0 : -0.25,
    duration: foldDuration,
    child: Icon(Icons.expand_more, size: size, color: color ?? Palette.of(context).muted),
  );
}

/// A collapsible section's header: the chevron on the left, 4px before
/// the label, both lightening on hover; a click folds or unfolds.
class FoldHeader extends StatefulWidget {
  const FoldHeader({
    super.key,
    required this.title,
    required this.open,
    required this.onToggle,
    this.trailing,
    this.padding = const EdgeInsets.symmetric(horizontal: rowInset, vertical: 3),
  });
  final String title;
  final bool open;
  final VoidCallback onToggle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  State<FoldHeader> createState() => _FoldHeaderState();
}

class _FoldHeaderState extends State<FoldHeader> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Row(
      children: [
        Expanded(
          child: Tooltip(
            message: widget.open ? '접기' : '펼치기',
            waitDuration: rowTooltipWait,
            child: Material(
              type: MaterialType.transparency,
              borderRadius: rowRadius,
              child: InkWell(
                onTap: widget.onToggle,
                onHover: (h) => setState(() => _hover = h),
                borderRadius: rowRadius,
                hoverColor: p.hover,
                highlightColor: p.pressed,
                child: Padding(
                  padding: widget.padding,
                  child: Row(
                    children: [
                      FoldChevron(open: widget.open, color: _hover ? p.text : p.muted),
                      const SizedBox(width: 4),
                      Expanded(child: SectionLabel(widget.title, color: _hover ? p.text : null)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        ?widget.trailing,
      ],
    );
  }
}

/// Which [FoldSection]s are folded, by id: the same in every session.
final _folded = <String, bool>{};

/// An inspector section that folds to its title: a click on the title (or
/// its chevron) folds or unfolds it.
class FoldSection extends StatefulWidget {
  const FoldSection({super.key, required this.id, required this.title, required this.children, this.trailing});
  final String id;
  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  State<FoldSection> createState() => _FoldSectionState();
}

class _FoldSectionState extends State<FoldSection> {
  @override
  Widget build(BuildContext context) {
    final folded = _folded[widget.id] ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FoldHeader(
          title: widget.title,
          open: !folded,
          onToggle: () => setState(() => _folded[widget.id] = !folded),
          trailing: widget.trailing,
        ),
        if (!folded) ...[const SizedBox(height: 4), ...widget.children],
      ],
    );
  }
}

/// A popup menu item at [menuItemHeight]. In a menu with any checkable
/// item every item passes [checked] (false for actions), so all labels
/// share one left edge.
PopupMenuItem<T> menuItem<T>(T value, String label, {bool? checked, bool enabled = true, Color? color}) =>
    PopupMenuItem<T>(
      value: value,
      enabled: enabled,
      height: menuItemHeight,
      child: Builder(
        builder: (context) {
          final p = Palette.of(context);
          return Row(
            children: [
              if (checked != null) ...[
                checked ? Icon(Icons.check, size: 15, color: p.accent) : const SizedBox(width: 15),
                const SizedBox(width: 8),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color),
                ),
              ),
            ],
          );
        },
      ),
    );

/// Where a menu opened at screen point [global] goes: menus live in the
/// (possibly zoomed) overlay, not in screen coordinates. (Same as
/// desktop_chrome's menuAt.)
RelativeRect _menuAt(BuildContext context, Offset global) {
  final box = Overlay.of(context).context.findRenderObject() as RenderBox?;
  final at = box?.globalToLocal(global) ?? global;
  return RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy);
}

/// Opens [items] as a menu at screen point [at], or, without it, below the
/// widget of [context] (a "⋯" button: wrap it in a [Builder] for its own
/// context).
Future<T?> showAppMenu<T>(BuildContext context, List<PopupMenuEntry<T>> items, {Offset? at}) {
  var point = at;
  if (point == null) {
    final box = context.findRenderObject() as RenderBox?;
    point = box == null || !box.hasSize ? Offset.zero : box.localToGlobal(box.size.bottomLeft(Offset.zero));
  }
  return showMenu<T>(
    context: context,
    position: _menuAt(context, point),
    items: items,
    popUpAnimationStyle: AnimationStyle.noAnimation,
  );
}

enum _FileSource { device, photos, project }

/// Offers project references only in the composer. Uploading into a folder
/// still goes directly to the device picker on desktop.
Future<List<UploadSource>> pickUploads(BuildContext context, {Future<void> Function()? browseProject}) async {
  final android = Os.isAndroid;
  _FileSource? from = _FileSource.device;
  if (Os.isIOS || android || (!isDesktop && browseProject != null)) {
    from = await showModalBottomSheet<_FileSource>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (Os.isIOS || android)
                ListTile(
                  leading: const Icon(Icons.photo_library_outlined),
                  title: Text(android ? '갤러리' : '사진 보관함'),
                  subtitle: const Text('사진과 동영상'),
                  onTap: () => Navigator.pop(context, _FileSource.photos),
                ),
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(browseProject == null ? '파일' : '이 기기에서 선택'),
                subtitle: Text(android ? '내 파일과 Google Drive' : Os.isIOS ? '파일 앱과 iCloud Drive' : '파일을 서버에 올립니다.'),
                onTap: () => Navigator.pop(context, _FileSource.device),
              ),
              if (browseProject != null)
                ListTile(
                  leading: const Icon(Icons.folder_special_outlined),
                  title: const Text('프로젝트 파일 선택'),
                  subtitle: const Text('서버에 있는 파일을 @경로로 입력합니다.'),
                  onTap: () => Navigator.pop(context, _FileSource.project),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  } else if (browseProject != null) {
    from = await showAppMenu<_FileSource>(context, [
      menuItem(_FileSource.device, '이 기기에서 선택'),
      menuItem(_FileSource.project, '프로젝트 파일 선택'),
    ]);
  }
  if (from == null || !context.mounted) return const [];
  if (from == _FileSource.project) {
    await browseProject!();
    return const [];
  }
  final type = from == _FileSource.photos ? FileType.media : FileType.any;
  // Android's photo picker: file_picker's media pick opens the documents
  // UI instead.
  if (android && type == FileType.media) {
    final media = await ImagePicker().pickMultipleMedia(requestFullMetadata: false);
    return [for (final m in media) UploadSource(m.name, m.length, m.openRead)];
  }
  final files = await FilePicker.pickFiles(type: type, dialogTitle: '서버에 올릴 파일 선택');
  return [for (final f in files) UploadSource(f.name, () async => await f.length() ?? 0, f.readAsByteStream)];
}

/// How many rows past their first [ClampedColumn.visible] the opened
/// [ClampedColumn]s show (0 or missing: folded), by id within the keyed
/// subtree they sit in (a server's home screen, a keyed sidebar or pane).
final _clampShown = <_ClampKey, int>{};

/// A [ClampedColumn]'s place: its id and the [LocalKey]s above it, so the
/// same list on another server (whose subtree is keyed apart) keeps its
/// own fold.
class _ClampKey {
  _ClampKey(this.scope, this.id);
  final List<Key> scope;
  final String id;

  @override
  bool operator ==(Object other) => other is _ClampKey && other.id == id && listEquals(other.scope, scope);

  @override
  int get hashCode => Object.hash(id, Object.hashAll(scope));
}

/// A list that shows its first [visible] rows, the next one fading out,
/// and a "더 보기" under them. Opened, it shows the rest a page at a time
/// ([page] rows more per "더 보기", so a list of thousands never lays them
/// all out at once), with "접기" at its foot. A list that is short enough
/// shows as it is.
class ClampedColumn extends StatefulWidget {
  const ClampedColumn({super.key, required this.id, required this.children, this.visible = 4});
  final String id;
  final List<Widget> children;
  final int visible;

  /// Rows each "더 보기" adds once opened.
  static const page = 100;

  @override
  State<ClampedColumn> createState() => _ClampedColumnState();
}

class _ClampedColumnState extends State<ClampedColumn> {
  static const _footerHeight = 36.0;

  _ClampKey? _key;

  /// Its fold's key: the keys above it cannot change while it is mounted
  /// (a new key there mounts it anew), so they are read once.
  _ClampKey get _clampKey {
    if (_key?.id == widget.id) return _key!;
    final scope = <Key>[];
    context.visitAncestorElements((e) {
      final k = e.widget.key;
      if (k is LocalKey) scope.add(k);
      return true;
    });
    return _key = _ClampKey(scope, widget.id);
  }

  int get _shown => _clampShown[_clampKey] ?? 0;
  set _shown(int v) => v == 0 ? _clampShown.remove(_clampKey) : _clampShown[_clampKey] = v;

  void _close() {
    setState(() => _shown = 0);
    // Folded, the list's top may be above the view: bring it back.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      final view = Scrollable.maybeOf(context)?.context.findRenderObject() as RenderBox?;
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
    final shown = _shown;
    final open = shown > 0;
    // Opened, the rows a "더 보기" brought; all of them, once few are left.
    var count = open ? widget.visible + shown : widget.visible;
    if (open && count + 1 >= rows.length) count = rows.length;
    void more() => setState(() => _shown = shown + ClampedColumn.page);

    final hidden = rows.length - count;
    final list = AnimatedSize(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
      alignment: Alignment.topCenter,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...rows.take(count),
          if (hidden > 0)
            // Faded, but still a row: it hovers and opens like the others.
            RepaintBoundary(
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (r) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.white, Color(0x00FFFFFF)],
                  stops: [0.05, 1],
                ).createShader(r),
                child: rows[count],
              ),
            ),
          if (!open)
            MoreButton(label: '$hidden개 더 보기', up: false, onTap: more)
          else
            SizedBox(
              height: _footerHeight,
              child: hidden == 0
                  ? null
                  : Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: 0.5,
                        child: MoreButton(label: '$hidden개 더 보기', up: false, onTap: more),
                      ),
                    ),
            ),
        ],
      ),
    );
    if (!open) return list;
    final scrollable = Scrollable.maybeOf(context);
    return Stack(
      children: [
        list,
        Positioned.fill(
          child: Flow(
            delegate: _ClampFooter(
              listContext: context,
              scrollable: scrollable,
              overlay: Overlay.maybeOf(context),
              screenBottom: MediaQuery.sizeOf(context).height -
                  math.max(MediaQuery.viewPaddingOf(context).bottom, MediaQuery.viewInsetsOf(context).bottom),
              hasMore: hidden > 0,
            ),
            children: [MoreButton(label: '접기', up: true, onTap: _close, floating: true)],
          ),
        ),
      ],
    );
  }
}

/// Keeps one footer button in place during scrolling. Computing the
/// translation at paint time keeps it in sync with the viewport.
class _ClampFooter extends FlowDelegate {
  _ClampFooter({
    required this.listContext,
    required this.scrollable,
    required this.overlay,
    required this.screenBottom,
    required this.hasMore,
  }) : super(repaint: scrollable?.position);

  final BuildContext listContext;
  final ScrollableState? scrollable;
  final OverlayState? overlay;
  final double screenBottom;
  final bool hasMore;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      BoxConstraints(maxWidth: constraints.maxWidth * (hasMore ? 0.5 : 1));

  @override
  void paintChildren(FlowPaintingContext context) {
    final button = context.getChildSize(0)!;
    final footer = context.size.height - (_ClampedColumnState._footerHeight + button.height) / 2;
    final list = listContext.findRenderObject() as RenderBox;
    final view = scrollable?.context.findRenderObject() as RenderBox?;
    final root = overlay?.context.findRenderObject() as RenderBox?;
    var top = footer;
    if (view != null && view.attached && view.hasSize) {
      var bottom = view.localToGlobal(Offset(0, view.size.height));
      if (root != null && root.attached) {
        final local = root.globalToLocal(bottom);
        if (local.dy > screenBottom) bottom = root.localToGlobal(Offset(local.dx, screenBottom));
      }
      top = math.min(footer, list.globalToLocal(bottom).dy - button.height - 20);
    }
    final center = context.size.width * (hasMore ? 0.75 : 0.5);
    context.paintChild(0, transform: Matrix4.translationValues(center - button.width / 2, math.max(0, top), 0));
  }

  @override
  bool shouldRepaint(_ClampFooter oldDelegate) =>
      scrollable != oldDelegate.scrollable || overlay != oldDelegate.overlay ||
      screenBottom != oldDelegate.screenBottom || hasMore != oldDelegate.hasMore;
}

/// "Show more" / "접기" under a clamped list or code: an arrow and a label,
/// muted, lightening on hover.
class MoreButton extends StatefulWidget {
  const MoreButton({
    super.key,
    required this.label,
    required this.up,
    required this.onTap,
    this.floating = false,
    this.start = false,
  });
  final String label;
  final bool up;
  final VoidCallback onTap;

  /// Over the list at the bottom of the view: a pill that reads over rows.
  final bool floating;

  /// At the start of its line, only as wide as its label (code and diff
  /// toggles), rather than across the list.
  final bool start;

  @override
  State<MoreButton> createState() => _MoreButtonState();
}

class _MoreButtonState extends State<MoreButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final color = _hover ? p.text : p.muted;
    final row = Row(
      mainAxisSize: widget.floating || widget.start ? MainAxisSize.min : MainAxisSize.max,
      mainAxisAlignment: widget.start ? MainAxisAlignment.start : MainAxisAlignment.center,
      children: [
        Icon(widget.up ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down, size: 15, color: color),
        const SizedBox(width: 3),
        // A narrow column ("1893개 더 보기" beside "접기") cuts it short.
        Flexible(
          child: Text(
            widget.label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: color),
          ),
        ),
      ],
    );
    if (widget.floating) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
            decoration: BoxDecoration(
              color: _hover ? p.panel2 : p.panel,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: p.border),
              boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 8, offset: Offset(0, 2))],
            ),
            child: row,
          ),
        ),
      );
    }
    final button = Material(
      type: MaterialType.transparency,
      borderRadius: rowRadius,
      child: InkWell(
        onTap: widget.onTap,
        onHover: (h) => setState(() => _hover = h),
        borderRadius: rowRadius,
        hoverColor: p.hover,
        highlightColor: p.pressed,
        child: Padding(
          padding: widget.start
              ? const EdgeInsets.symmetric(horizontal: 4, vertical: 4)
              : const EdgeInsets.symmetric(vertical: 4),
          child: row,
        ),
      ),
    );
    if (widget.start) return Align(alignment: AlignmentDirectional.centerStart, child: button);
    return Padding(padding: const EdgeInsets.only(top: 2), child: button);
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

/// [showDialog] with the app's motion ([dialogAnimation], [PopIn]). On a
/// phone's width the dialog keeps closer to the screen's edges, and its
/// buttons to its own.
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
  builder: (context) {
    final child = PopIn(child: builder(context));
    if (!isPhoneWidth(context)) return child;
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        dialogTheme: theme.dialogTheme.copyWith(
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        ),
      ),
      child: child,
    );
  },
);

/// Narrower than a tablet: dialogs keep tighter paddings.
bool isPhoneWidth(BuildContext context) => MediaQuery.sizeOf(context).width < 600;

/// An [AlertDialog]'s title padding: tighter on a phone's width, the
/// default elsewhere.
EdgeInsetsGeometry? dialogTitlePadding(BuildContext context) =>
    isPhoneWidth(context) ? const EdgeInsets.fromLTRB(16, 16, 16, 0) : null;

/// An [AlertDialog]'s content padding: tighter on a phone's width, the
/// default elsewhere.
EdgeInsetsGeometry? dialogContentPadding(BuildContext context) =>
    isPhoneWidth(context) ? const EdgeInsets.fromLTRB(16, 12, 16, 16) : null;

/// A dialog's title, held to three lines (one made from a prompt or a file
/// name can run long); the whole of it on hover or a long press.
class DialogTitle extends StatelessWidget {
  const DialogTitle(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final title = Text(
      text,
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.titleMedium,
    );
    // Only a title that may be cut short says itself again.
    if (text.length < 80) return title;
    return Tooltip(message: text, waitDuration: rowTooltipWait, child: title);
  }
}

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

/// Text that shows its first [maxLines] lines, the last fading out, and a
/// "더 보기" under them when there is more; opened, all of it with "접기" at
/// its foot. Selectable either way it is drawn in full.
class ClampedText extends StatefulWidget {
  const ClampedText(this.text, {super.key, this.style, this.maxLines = 4, this.textAlign});
  final String text;
  final TextStyle? style;
  final int maxLines;
  final TextAlign? textAlign;

  @override
  State<ClampedText> createState() => _ClampedTextState();
}

class _ClampedTextState extends State<ClampedText> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    return LayoutBuilder(
      builder: (context, box) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: widget.maxLines,
          textAlign: widget.textAlign ?? TextAlign.start,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: box.maxWidth);
        final long = painter.didExceedMaxLines;
        painter.dispose();
        if (!long) return SelectableText(widget.text, style: style, textAlign: widget.textAlign);
        if (_open) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(widget.text, style: style, textAlign: widget.textAlign),
              MoreButton(label: '접기', up: true, onTap: () => setState(() => _open = false)),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (r) => const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Colors.white, Color(0x00FFFFFF)],
                stops: [0, 0.55, 1],
              ).createShader(r),
              child: Text(
                widget.text,
                style: style,
                maxLines: widget.maxLines,
                overflow: TextOverflow.clip,
                textAlign: widget.textAlign,
              ),
            ),
            MoreButton(label: '더 보기', up: false, onTap: () => setState(() => _open = true)),
          ],
        );
      },
    );
  }
}

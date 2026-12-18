// When a session's alert becomes a notification, and what it says.
import 'package:flutter/widgets.dart';

import '../core/models.dart';
import 'notices.dart';

/// Sessions on screen, as "serverId|sessionId": a session view counts
/// itself in while it shows (see [OnScreenSession]). Counted, since a
/// view being replaced can overlap its successor for a frame.
abstract final class VisibleSessions {
  static final Map<String, int> _shown = {};

  static String key(String serverId, String sessionId) => '$serverId|$sessionId';

  static void add(String key) => _shown[key] = (_shown[key] ?? 0) + 1;

  static void remove(String key) {
    final n = (_shown[key] ?? 0) - 1;
    if (n > 0) {
      _shown[key] = n;
    } else {
      _shown.remove(key);
    }
  }

  static bool contains(String key) => _shown.containsKey(key);
}

/// Counts its session in [VisibleSessions] while it shows. Mounted is
/// not enough: on a phone the session's page stays mounted under a page
/// pushed over it (a preview, a shell, a browser), and the session is
/// not on screen then. The navigator turns tickers off for a page under
/// an opaque one, so that is what tells the two apart.
class OnScreenSession extends StatefulWidget {
  const OnScreenSession({super.key, required this.serverId, required this.sessionId, required this.child});

  final String serverId;
  final String sessionId;
  final Widget child;

  @override
  State<OnScreenSession> createState() => _OnScreenSessionState();
}

class _OnScreenSessionState extends State<OnScreenSession> {
  String? _counted;

  void _count() {
    final key = TickerMode.valuesOf(context).enabled ? VisibleSessions.key(widget.serverId, widget.sessionId) : null;
    if (key == _counted) return;
    if (_counted case final old?) VisibleSessions.remove(old);
    if (key != null) VisibleSessions.add(key);
    _counted = key;
  }

  // Runs again whenever the ticker mode above changes.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _count();
  }

  @override
  void didUpdateWidget(OnScreenSession old) {
    super.didUpdateWidget(old);
    _count();
  }

  @override
  void dispose() {
    if (_counted case final old?) VisibleSessions.remove(old);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Whether an alert is worth a notification: the platform has them, the
/// user wants this kind, and the user is not already looking at the
/// session (the app in front with it on screen).
bool shouldNotify({required bool supported, required bool enabled, required bool foreground, required bool visible}) =>
    supported && enabled && !(foreground && visible);

/// The notification's title: the session's.
String alertTitle(String title) => title.trim().isEmpty ? 'Halyard' : title.trim();

/// The notification's text for [kind], with the server's [detail]; for a
/// turn that left work running, how many [agents] and [workflows] still go.
String alertBody(AlertKind kind, String detail, {int agents = 0, int workflows = 0}) {
  final d = detail.trim();
  final more = d.isEmpty ? '' : ': $d';
  final still = [if (workflows > 0) '워크플로 $workflows개', if (agents > 0) '에이전트 $agents개'].join('·');
  return switch (kind) {
    AlertKind.done => '작업 완료$more',
    AlertKind.background => '응답 완료 · ${still.isEmpty ? '백그라운드' : still} 진행 중$more',
    AlertKind.question => '질문이 있습니다$more',
    AlertKind.permission => '권한 요청$more',
    AlertKind.error => '오류로 작업이 멈췄습니다$more',
  };
}

NoticeKind noticeKind(AlertKind kind) => switch (kind) {
  AlertKind.done || AlertKind.background => NoticeKind.done,
  AlertKind.question => NoticeKind.question,
  AlertKind.permission => NoticeKind.permission,
  AlertKind.error => NoticeKind.error,
};

/// One notification per session: a newer one replaces the last.
int alertId(String key) => key.hashCode & 0x7fffffff;

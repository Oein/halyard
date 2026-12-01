import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/platform/tray.dart';

void main() {
  test("the tray's menu: open, the sessions waiting and working, quit", () {
    final now = DateTime.now().toUtc();
    SessionInfo s(String id, String state, int minutesAgo, {bool archived = false}) => SessionInfo.fromJson({
      'id': id,
      'title': id == 'untitled' ? '' : 'Session $id',
      'state': state,
      'archived': archived,
      'lastActiveAt': now.subtract(Duration(minutes: minutesAgo)).toIso8601String(),
    });
    final items = AppTray.menuItems('srv', [
      s('a', 'working', 5),
      s('b', 'waiting', 1),
      s('c', 'idle', 0),
      s('d', 'working', 2),
      s('untitled', 'waiting', 3),
      s('e', 'waiting', 0, archived: true),
    ]);
    final labels = [for (final i in items) i.type == 'separator' ? '—' : i.label];
    expect(labels, [
      'Halyard 열기',
      '—',
      'Session b · 응답 필요',
      '제목 없음 · 응답 필요',
      'Session d · 작업 중',
      'Session a · 작업 중',
      '—',
      'Halyard 종료',
    ]);
    expect(items[2].key, 'session:srv|b', reason: 'opens it as a notification does');
    // Nothing going on: open and quit only.
    expect(AppTray.menuItems('srv', [s('c', 'idle', 0)]).where((i) => i.type != 'separator').map((i) => i.key), [
      'open',
      'quit',
    ]);
  });
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/platform/notifications.dart';
import 'package:remote_cl/state/alerts.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/state/notices.dart';
import 'package:remote_cl/ui/notification_center.dart';
import 'package:remote_cl/ui/settings_screen.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

class _FakeNotifications extends Notifications {
  _FakeNotifications({this.supported = true});

  @override
  final bool supported;
  bool granted = true;
  final shown = <({int id, String title, String body, String? payload})>[];
  int asked = 0;

  @override
  Future<void> init({void Function(String payload)? onTap}) async {}

  @override
  Future<bool> requestPermission() async {
    asked++;
    return granted;
  }

  @override
  Future<void> show({required int id, required String title, required String body, String? payload}) async =>
      shown.add((id: id, title: title, body: body, payload: payload));
}

void main() {
  testWidgets('toasts and remote upload actions are available in the notification center', (tester) async {
    final notices = NoticeStore();
    addTearDown(notices.dispose);
    var uploads = 0;
    await tester.pumpWidget(
      NoticeScope(
        store: notices,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: Builder(builder: (context) => Column(
              children: [
                TextButton(onPressed: () => showToast(context, '일반 알림'), child: const Text('테스트 알림')),
                NotificationCenterButton(notices: notices),
              ],
            )),
          ),
        ),
      ),
    );
    await tester.tap(find.text('테스트 알림'));
    notices.add(AppNotice('원격 사본 수정', actionLabel: '서버에 업로드', onUpload: () async { uploads++; }));
    await tester.pump();
    expect(notices.unread, 2);
    // Up at the top for a moment, not a snack bar over the composer; one
    // added without a toast (a changed remote copy) stays quiet.
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('일반 알림'), findsOneWidget);
    expect(find.text('원격 사본 수정'), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getRect(find.text('일반 알림')).bottom, lessThan(200));
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('일반 알림'), findsNothing);
    expect(notices.unread, 2);

    // Opening the center takes the toast away: the list says it.
    await tester.tap(find.text('테스트 알림'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('일반 알림'), findsOneWidget);
    notices.remove(notices.entries.first.key);

    await tester.tap(find.byTooltip('알림 센터'));
    await tester.pumpAndSettle();
    expect(notices.unread, 0);
    expect(find.text('일반 알림'), findsOneWidget);
    expect(find.text('원격 사본 수정'), findsOneWidget);
    expect(uploads, 0);
    await tester.tap(find.text('서버에 업로드'));
    await tester.pumpAndSettle();
    expect(uploads, 1);
    expect(find.text('원격 사본 수정'), findsNothing);
  });

  test('app-wide mute survives reload and stops blocking when it expires', () async {
    final before = DateTime.now();
    final key = await DhKeyPair.generate();
    final storage = AppStorage(_Mem());
    final app = await AppState.forTest(storage, key);
    final notifications = _FakeNotifications();
    final previous = Notifications.instance;
    Notifications.instance = notifications;
    addTearDown(() => Notifications.instance = previous);

    await app.setAppMute(60);
    final restored = await AppState.forTest(storage, key);
    expect(restored.muteUntil, app.muteUntil);
    expect(
      DateTime.fromMillisecondsSinceEpoch(restored.muteUntil).difference(before).inMinutes,
      60,
    );
    final notice = SessionAlert(sessionId: 's', kind: AlertKind.done, title: 'test', detail: '');
    restored.onSessionAlert('server', notice);
    expect(notifications.shown, isEmpty);
    restored.muteUntil = before.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch;
    restored.onSessionAlert('server', notice);
    expect(notifications.shown, hasLength(1));
    await restored.setAppMute(0);
    expect((await AppState.forTest(storage, key)).muteUntil, 0);
  });

  late Notifications real;
  setUp(() => real = Notifications.instance);
  tearDown(() => Notifications.instance = real);

  test('an alert push is read, and an unknown kind is dropped', () {
    final a = SessionAlert.fromJson({
      'sessionId': 's1',
      'kind': 'permission',
      'title': 'Fix the build',
      'detail': 'Bash: go test ./...',
      'time': '2026-12-01T10:00:00Z',
    })!;
    expect(a.sessionId, 's1');
    expect(a.kind, AlertKind.permission);
    expect(a.title, 'Fix the build');
    expect(a.detail, 'Bash: go test ./...');
    expect(a.time, DateTime.utc(2026, 12, 1, 10).toLocal());

    final bare = SessionAlert.fromJson({'sessionId': 's2', 'kind': 'done', 'title': 'x'})!;
    expect(bare.detail, '');
    expect(bare.time, isNull);

    expect(SessionAlert.fromJson({'sessionId': 's3', 'kind': 'celebration'}), isNull);
    expect(SessionAlert.fromJson({'kind': 'done'}), isNull);
  });

  test('a notification shows unless turned off, unsupported, or the session is in view', () {
    bool decide({bool supported = true, bool enabled = true, bool foreground = true, bool visible = true}) =>
        shouldNotify(supported: supported, enabled: enabled, foreground: foreground, visible: visible);
    expect(decide(), isFalse, reason: 'looking at it');
    expect(decide(visible: false), isTrue, reason: 'another session on screen');
    expect(decide(foreground: false), isTrue, reason: 'the app is in the background');
    expect(decide(foreground: false, visible: false), isTrue);
    expect(decide(foreground: false, enabled: false), isFalse, reason: 'turned off');
    expect(decide(foreground: false, supported: false), isFalse, reason: 'iOS and the rest');
  });

  test('the text says what happened, in Korean', () {
    expect(alertTitle(''), 'Halyard');
    expect(alertTitle('Fix the build'), 'Fix the build');
    expect(alertBody(AlertKind.done, ''), '작업 완료');
    expect(alertBody(AlertKind.done, 'All tests pass.'), '작업 완료: All tests pass.');
    expect(alertBody(AlertKind.question, 'Which one?'), '질문이 있습니다: Which one?');
    expect(alertBody(AlertKind.question, ''), '질문이 있습니다');
    expect(alertBody(AlertKind.permission, 'Bash: ls'), '권한 요청: Bash: ls');
    expect(alertBody(AlertKind.error, 'rate limited'), '오류로 작업이 멈췄습니다: rate limited');
    // The turn is over but its agents go on: not finished yet.
    expect(
      alertBody(AlertKind.background, 'Started the review.', workflows: 2, agents: 1),
      '응답 완료 · 워크플로 2개·에이전트 1개 진행 중: Started the review.',
    );
    expect(alertBody(AlertKind.background, ''), '응답 완료 · 백그라운드 진행 중');
    expect(SessionAlert.fromJson({'sessionId': 's', 'kind': 'background'})?.kind, AlertKind.background);
  });

  test('visible sessions are counted while their views are up', () {
    final k = VisibleSessions.key('srv', 's1');
    VisibleSessions.add(k);
    VisibleSessions.add(k);
    VisibleSessions.remove(k);
    expect(VisibleSessions.contains(k), isTrue);
    VisibleSessions.remove(k);
    expect(VisibleSessions.contains(k), isFalse);
  });

  testWidgets('a session counts as on screen only while no page covers it', (tester) async {
    final key = VisibleSessions.key('srv', 's1');
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: const OnScreenSession(serverId: 'srv', sessionId: 's1', child: Text('session')),
      ),
    );
    expect(VisibleSessions.contains(key), isTrue);

    // A full page over it (a preview, a shell): still mounted, not shown.
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Text('preview')));
    await tester.pumpAndSettle();
    expect(find.text('session', skipOffstage: false), findsOneWidget);
    expect(VisibleSessions.contains(key), isFalse);

    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(VisibleSessions.contains(key), isTrue);

    await tester.pumpWidget(const SizedBox());
    expect(VisibleSessions.contains(key), isFalse);
  });

  test('the app notifies by the kind turned on, the window and the view', () async {
    final fake = Notifications.instance = _FakeNotifications();
    final app = await AppState.forTest(AppStorage(_Mem()), await DhKeyPair.generate());
    final key = VisibleSessions.key('srv', 's1');
    final alert = SessionAlert(sessionId: 's1', kind: AlertKind.done, title: 'Fix it', detail: 'Done.');

    app.foreground = false;
    app.onSessionAlert('srv', alert);
    expect(fake.shown.single.title, 'Fix it');
    expect(fake.shown.single.body, '작업 완료: Done.');
    expect(fake.shown.single.payload, 'srv|s1');

    // In front with the session on screen: nothing.
    app.foreground = true;
    VisibleSessions.add(key);
    addTearDown(() => VisibleSessions.remove(key));
    app.onSessionAlert('srv', alert);
    expect(fake.shown, hasLength(1));

    // Another session on screen: shown.
    app.onSessionAlert('srv', SessionAlert(sessionId: 's2', kind: AlertKind.question));
    expect(fake.shown.last.body, '질문이 있습니다');
    expect(fake.shown.last.title, 'Halyard');

    app.setNotify(AlertKind.error, false);
    app.onSessionAlert('srv', SessionAlert(sessionId: 's2', kind: AlertKind.error, detail: 'boom'));
    expect(fake.shown, hasLength(2));
  });

  test('nothing is notified where notifications are not supported', () async {
    final fake = Notifications.instance = _FakeNotifications(supported: false);
    final app = await AppState.forTest(AppStorage(_Mem()), await DhKeyPair.generate());
    app.foreground = false;
    app.onSessionAlert('srv', SessionAlert(sessionId: 's1', kind: AlertKind.done));
    expect(fake.shown, isEmpty);
    expect(await fake.sendTest(), isFalse);
  });

  Future<AppState> pumpSettings(WidgetTester tester, _Mem kv) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(kv), key)))!;
    await tester.binding.setSurfaceSize(const Size(900, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: const Scaffold(body: SingleChildScrollView(child: NotificationSettings())),
        ),
      ),
    );
    return app;
  }

  testWidgets('each kind is a switch, on by default, and is kept', (tester) async {
    Notifications.instance = _FakeNotifications();
    final kv = _Mem();
    final app = await pumpSettings(tester, kv);
    for (final label in ['작업 완료', '질문', '권한 요청', '오류로 중단']) {
      expect(find.widgetWithText(SwitchListTile, label), findsOneWidget);
    }
    expect(tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).every((s) => s.value), isTrue);

    await tester.tap(find.widgetWithText(SwitchListTile, '권한 요청'));
    await tester.pump();
    expect(app.notifyOn(AlertKind.permission), isFalse);
    expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '권한 요청')).value, isFalse);

    final again = (await tester.runAsync(() => AppState.forTest(AppStorage(kv), app.identity)))!;
    expect(again.notifyOn(AlertKind.permission), isFalse);
    expect(again.notifyOn(AlertKind.done), isTrue);
  });

  testWidgets('the test button shows a notification, or says permission is missing', (tester) async {
    final fake = Notifications.instance = _FakeNotifications();
    await pumpSettings(tester, _Mem());
    await tester.tap(find.text('테스트 알림 보내기'));
    await tester.pump();
    expect(fake.asked, 1);
    expect(fake.shown.single.title, 'Halyard');

    fake.granted = false;
    await tester.tap(find.text('테스트 알림 보내기'));
    await tester.pump();
    expect(fake.shown, hasLength(1));
    expect(find.textContaining('알림 권한이 없습니다'), findsOneWidget);
  });

  testWidgets('where they are not supported, the section only says so', (tester) async {
    Notifications.instance = _FakeNotifications(supported: false);
    await pumpSettings(tester, _Mem());
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.text('테스트 알림 보내기'), findsNothing);
    expect(find.textContaining('macOS, Android, Windows'), findsOneWidget);
  });

  group('notification center rows', () {
    Future<void> open(WidgetTester tester, NoticeStore notices, {double width = 360, double scale = 1}) async {
      tester.view.physicalSize = Size(width, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        NoticeScope(
          store: notices,
          child: MaterialApp(
            theme: buildTheme(Brightness.dark),
            builder: (c, child) =>
                MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
            home: Scaffold(body: NotificationCenterButton(notices: notices)),
          ),
        ),
      );
      await tester.tap(find.byTooltip('알림 센터'));
      await tester.pumpAndSettle();
    }

    AppNotice session(String title, String body, {VoidCallback? open, String group = 's1'}) => AppNotice(
      '$title\n응답 완료: $body',
      title: title,
      status: '응답 완료 · 에이전트 4개 진행 중',
      body: body,
      kind: NoticeKind.done,
      group: group,
      actionLabel: '세션 열기',
      onAction: open ?? () {},
    );

    testWidgets('notices of a session are grouped, newest first, older ones on request', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      notices.add(session('첫 세션', '처음 답'));
      notices.add(session('다른 세션', '다른 답', group: 's2'));
      notices.add(session('첫 세션', '나중 답'));
      await open(tester, notices);
      expect(find.text('나중 답'), findsOneWidget);
      expect(find.text('처음 답'), findsNothing);
      expect(find.text('이전 알림 1개'), findsOneWidget);
      // The group with the newest notice comes first.
      expect(tester.getTopLeft(find.text('나중 답')).dy, lessThan(tester.getTopLeft(find.text('다른 답')).dy));
      expect(find.text('세션 열기'), findsNothing);
      await tester.tap(find.text('이전 알림 1개'));
      await tester.pump();
      expect(find.text('처음 답'), findsOneWidget);
      expect(find.text('이전 알림 접기'), findsOneWidget);
    });

    testWidgets('unread ones are marked while open, and a tap on the row opens the session', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      var opened = 0;
      notices.add(AppNotice('이미 읽음')..read = true);
      notices.add(session('세션', '내용', open: () => opened++));
      await open(tester, notices);
      expect(notices.unread, 0);
      final dots = find.byWidgetPredicate(
        (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).shape == BoxShape.circle,
      );
      expect(dots, findsOneWidget);
      await tester.tap(find.text('내용'));
      await tester.pumpAndSettle();
      expect(opened, 1);
      // The panel closed first.
      expect(find.text('알림 센터'), findsNothing);
    });

    testWidgets('clear all keeps a transfer under way', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      final progress = ValueNotifier<TransferProgress?>(TransferProgress(1, 4));
      notices.add(AppNotice('받는 중', progress: progress));
      notices.add(AppNotice('끝난 알림'));
      await open(tester, notices);
      await tester.tap(find.text('모두 지우기'));
      await tester.pumpAndSettle();
      expect(find.text('끝난 알림'), findsNothing);
      expect(find.text('받는 중'), findsOneWidget);
      expect(notices.entries.length, 1);
    });

    testWidgets('a long error without an action expands on tap and can be copied', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      final long = '업로드 실패: ${'아주 긴 오류 설명 ' * 20}끝';
      notices.add(AppNotice(long, kind: NoticeKind.error));
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await open(tester, notices);
      expect(find.byType(SelectableText), findsNothing);
      await tester.tap(find.textContaining('업로드 실패'));
      await tester.pump();
      expect(find.byType(SelectableText), findsOneWidget);
      await tester.tap(find.text('복사'));
      await tester.pump();
      expect(copied, long);
    });

    testWidgets('the close button and swipe remove a notice', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      notices.add(AppNotice('하나'));
      notices.add(AppNotice('둘'));
      // Swiping is for touch.
      debugIsDesktop = false;
      addTearDown(() => debugIsDesktop = null);
      await open(tester, notices);
      await tester.tap(find.byTooltip('알림 지우기').first);
      await tester.pumpAndSettle();
      expect(find.text('둘'), findsNothing);
      await tester.fling(find.text('하나'), const Offset(-300, 0), 2000);
      await tester.pumpAndSettle();
      expect(find.text('하나'), findsNothing);
      expect(find.text('알림이 없습니다'), findsOneWidget);
    });

    testWidgets('narrow width and large text do not overflow, and touch targets are 40 dp', (tester) async {
      final notices = NoticeStore();
      addTearDown(notices.dispose);
      notices.add(session('아주 아주 긴 세션 제목이 한 줄에 다 들어가지 않을 만큼 길다', '긴 내용 ' * 40));
      notices.add(AppNotice('파일', progress: ValueNotifier(TransferProgress(1, 3))));
      notices.add(AppNotice('원격 사본', actionLabel: '서버에 업로드', onUpload: () async {}));
      await open(tester, notices, width: 320, scale: 2);
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byTooltip('알림 지우기').first).height, greaterThanOrEqualTo(40));
      expect(tester.getSize(find.widgetWithText(FilledButton, '서버에 업로드')).height, greaterThanOrEqualTo(40));
    });
  });
}

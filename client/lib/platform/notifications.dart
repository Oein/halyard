// The system's notifications, for what sessions want the user to know
// while the app is not in front. macOS, Android and Windows only: iOS
// gets APNs pushes from the server instead, and the other platforms have
// nothing the app ships for.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:window_manager/window_manager.dart';

/// Shows notifications. [instance] is the one the app uses; tests put a
/// fake there, since the plugin has no platform side under `flutter test`.
abstract class Notifications {
  static Notifications instance = PluginNotifications();

  /// Whether this platform shows the app's notifications at all.
  bool get supported;

  /// Sets the plugin up once at startup. [onTap] gets the payload of a
  /// notification the user clicked, also one that launched the app.
  Future<void> init({void Function(String payload)? onTap});

  /// Asks for the system's permission where it needs one; true when
  /// notifications can be shown.
  Future<bool> requestPermission();

  /// Shows a notification; one with the same [id] replaces it.
  Future<void> show({required int id, required String title, required String body, String? payload});

  /// Whether a transfer can go on while the app is not in front, with an
  /// ongoing notification that shows how far it is: Android, where a
  /// foreground service keeps the app running for it.
  bool get keepsTransfers => false;

  /// Shows a transfer under way as an ongoing notification with [done] of
  /// it (0 to 1, null while unknown) as a bar, and keeps the app running
  /// behind it. Called again, it brings the notification up to date.
  Future<void> showTransfer({required String title, required String body, double? done}) async {}

  /// Takes that notification down and lets the app rest again.
  Future<void> endTransfer() async {}

  /// Tells what came of a transfer in a quiet notification that stays.
  Future<void> tellTransfer({required String title, required String body}) async {}

  /// Shows a sample notification right away, asking for permission first
  /// if need be. False when there is no permission.
  Future<bool> sendTest() async {
    if (!supported || !await requestPermission()) return false;
    await show(id: _testId, title: 'Halyard', body: '알림이 이렇게 표시됩니다.');
    return true;
  }

  static const _testId = 1;
}

/// The real thing, through flutter_local_notifications.
class PluginNotifications extends Notifications {
  final _plugin = FlutterLocalNotificationsPlugin();
  Future<bool>? _ready;

  @override
  bool get supported => !kIsWeb && (Platform.isMacOS || Platform.isAndroid || Platform.isWindows);

  @override
  Future<void> init({void Function(String payload)? onTap}) async {
    if (!supported) return;
    _ready ??= _init(onTap);
    await _ready;
  }

  Future<bool> _init(void Function(String payload)? onTap) async {
    void tapped(NotificationResponse r) {
      final p = r.payload;
      if (p == null || p.isEmpty) return;
      unawaited(_toFront());
      onTap?.call(p);
    }

    try {
      final ok = await _plugin.initialize(
        settings: InitializationSettings(
          // White on transparent: Android draws the small icon from its
          // alpha only. Kept from resource shrinking by res/raw/keep.xml.
          android: const AndroidInitializationSettings('@drawable/ic_stat_halyard'),
          // Asked for by requestPermission instead, below.
          macOS: const DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
          windows: WindowsInitializationSettings(
            appName: 'Halyard',
            // Fixed: Windows keeps the app's notification settings under them.
            appUserModelId: 'Oein.Halyard',
            guid: '6f4b5a7e-2c1d-4e8f-9a3b-8d2c71e5f0a4',
            iconPath: _windowsIcon(),
          ),
        ),
        onDidReceiveNotificationResponse: tapped,
      );
      // A notification clicked while the app was not running started it.
      final launch = await _plugin.getNotificationAppLaunchDetails();
      final r = launch?.notificationResponse;
      if ((launch?.didNotificationLaunchApp ?? false) && r != null) tapped(r);
      // On by default, so asked for once up front; the system remembers
      // the answer and does not ask again.
      unawaited(requestPermission());
      return ok ?? false;
    } catch (e) {
      debugPrint('notifications: $e');
      return false;
    }
  }

  /// The app's icon in the Windows build's assets, for the toasts.
  static String? _windowsIcon() {
    if (kIsWeb || !Platform.isWindows) return null;
    final dir = File(Platform.resolvedExecutable).parent.path;
    final f = File('$dir\\data\\flutter_assets\\assets\\icon.png');
    return f.existsSync() ? f.path : null;
  }

  /// Desktop: the window comes forward for the session clicked.
  static Future<void> _toFront() async {
    if (kIsWeb || !(Platform.isMacOS || Platform.isWindows)) return;
    try {
      // As the menu bar item opens it: back in the Dock too, when it was
      // hidden there (tray.dart).
      if (Platform.isMacOS) await windowManager.setSkipTaskbar(false);
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {
      // not set up (tests, a build without it)
    }
  }

  @override
  Future<bool> requestPermission() async {
    if (!supported) return false;
    try {
      if (Platform.isAndroid) {
        final android = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
        // Android 13 and later ask; older ones answer from the settings.
        return await android?.requestNotificationsPermission() ?? await android?.areNotificationsEnabled() ?? false;
      }
      if (Platform.isMacOS) {
        final mac = _plugin.resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>();
        return await mac?.requestPermissions(alert: true, sound: true) ?? false;
      }
      // Windows has no permission to ask for; the user turns the app's
      // notifications off in the system's settings.
      return true;
    } catch (e) {
      debugPrint('notifications: $e');
      return false;
    }
  }

  @override
  bool get keepsTransfers => !kIsWeb && Platform.isAndroid;

  static const _transferId = 2;

  /// What transfers came to: a few ids in turn, so that one does not
  /// replace the one before it.
  static const _resultIds = 16;
  int _results = 0;

  /// When the foreground service was started, while it runs.
  DateTime? _keeping;

  /// One at a time, in the order asked for: an end never overtakes the
  /// start before it.
  Future<void> _transfers = Future.value();

  Future<void> _transfer(Future<void> Function() step) => _transfers = _transfers.then((_) async {
    try {
      await step();
    } catch (e) {
      // No permission, or the system did not let the service start: the
      // transfer goes on without it for as long as the app is kept.
      debugPrint('transfer notification: $e');
    }
  });

  AndroidNotificationDetails _transferDetails({double? done, bool ongoing = true}) => AndroidNotificationDetails(
    'transfers',
    '파일 전송',
    channelDescription: '파일을 내려받는 동안의 진행 상황과 결과',
    // In the shade, without a sound or a banner for every step.
    importance: Importance.low,
    priority: Priority.low,
    playSound: false,
    enableVibration: false,
    onlyAlertOnce: true,
    ongoing: ongoing,
    autoCancel: !ongoing,
    showProgress: ongoing,
    maxProgress: 1000,
    progress: ((done ?? 0) * 1000).round(),
    indeterminate: ongoing && done == null,
    category: ongoing ? AndroidNotificationCategory.progress : null,
  );

  @override
  Future<void> showTransfer({required String title, required String body, double? done}) {
    if (!keepsTransfers) return Future.value();
    return _transfer(() async {
      await init();
      final details = _transferDetails(done: done);
      if (_keeping != null) {
        // The service's notification, brought up to date under its id.
        await _plugin.show(
          id: _transferId,
          title: title,
          body: body,
          notificationDetails: NotificationDetails(android: details),
        );
        return;
      }
      _keeping = DateTime.now();
      await _plugin
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.startForegroundService(
            id: _transferId,
            title: title,
            body: body,
            notificationDetails: details,
            // Not brought back after the app was killed: the transfer
            // died with it.
            startType: AndroidServiceStartType.startNotSticky,
            foregroundServiceTypes: {AndroidServiceForegroundType.foregroundServiceTypeDataSync},
          );
    });
  }

  @override
  Future<void> endTransfer() {
    if (!keepsTransfers) return Future.value();
    return _transfer(() async {
      final since = _keeping;
      if (since == null) return;
      // Android kills an app that stops a foreground service before the
      // service got to start, so one just asked for is given a moment.
      final left = const Duration(seconds: 1) - DateTime.now().difference(since);
      if (left > Duration.zero) await Future<void>.delayed(left);
      _keeping = null;
      try {
        await _plugin
            .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
            ?.stopForegroundService();
      } finally {
        // Left over when the service could not start and the progress
        // was shown as a plain notification.
        await _plugin.cancel(id: _transferId);
      }
    });
  }

  @override
  Future<void> tellTransfer({required String title, required String body}) {
    if (!keepsTransfers) return Future.value();
    return _transfer(() async {
      await init();
      await _plugin.show(
        id: _transferId + 1 + _results++ % _resultIds,
        title: title,
        body: body,
        notificationDetails: NotificationDetails(android: _transferDetails(ongoing: false)),
      );
    });
  }

  @override
  Future<void> show({required int id, required String title, required String body, String? payload}) async {
    if (!supported) return;
    await init();
    try {
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        payload: payload,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'sessions',
            '세션 알림',
            channelDescription: '작업 완료, 질문, 권한 요청, 오류로 멈춘 작업',
            importance: Importance.high,
            priority: Priority.high,
            styleInformation: BigTextStyleInformation(body),
          ),
          macOS: const DarwinNotificationDetails(presentBanner: true, presentList: true, presentSound: true),
        ),
      );
    } catch (e) {
      // No permission (macOS throws then), or the system said no.
      debugPrint('notification: $e');
    }
  }
}

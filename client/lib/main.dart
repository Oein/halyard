import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'core/models.dart';
import 'platform/app_version.dart';
import 'platform/notifications.dart';
import 'platform/tray.dart';
import 'state/app_state.dart';
import 'ui/desktop_chrome.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initDesktopWindow();
  final state = await AppState.load();
  await AppVersion.load();
  // In a browser, opened from a share link: join what it shares.
  final shared = kIsWeb ? PairLink.fromSharePage(Uri.base) : null;
  if (shared != null) await state.pair(shared);
  // Not awaited: the window should not wait on the permission prompt.
  unawaited(Notifications.instance.init(onTap: state.openFromNotification));
  unawaited(AppTray.instance.init(state));
  runApp(RemoteClApp(state: state));
}

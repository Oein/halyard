import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'platform/notifications.dart';
import 'state/app_state.dart';
import 'ui/desktop_chrome.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initDesktopWindow();
  final state = await AppState.load();
  // Not awaited: the window should not wait on the permission prompt.
  unawaited(Notifications.instance.init(onTap: state.openFromNotification));
  runApp(RemoteClApp(state: state));
}

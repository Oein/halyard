import 'package:flutter/material.dart';

import 'app.dart';
import 'state/app_state.dart';
import 'ui/desktop_chrome.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initDesktopWindow();
  final state = await AppState.load();
  runApp(RemoteClApp(state: state));
}

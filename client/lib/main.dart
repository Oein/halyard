import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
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
  // In a browser, opened from a share link: join what it shares. Each link is its own guest (own identity), or a
  // guest that joined several would see all of them.
  final shared = kIsWeb ? PairLink.fromSharePage(Uri.base) : null;
  final scope = shared == null ? null : await _shareScope(shared);
  final state = await AppState.load(identityScope: scope, connect: shared == null);
  await AppVersion.load();
  if (shared != null) await state.pair(shared);
  // Not awaited: the window should not wait on the permission prompt.
  unawaited(Notifications.instance.init(onTap: state.openFromNotification));
  unawaited(AppTray.instance.init(state));
  state.updater.start(AppVersion.name);
  runApp(RemoteClApp(state: state));
}

/// Names a share link's identity. Hashed so the token itself never lands in a storage key.
Future<String> _shareScope(PairLink link) async {
  final h = await Sha256().hash(utf8.encode('${link.serverId}\n${link.code}'));
  return [for (final b in h.bytes.take(16)) b.toRadixString(16).padLeft(2, '0')].join();
}

// What the app runs on. dart:io's Platform throws in a browser; here a
// browser is none of the platforms, since what they are asked for (files,
// windows, the tray, other programs) it has none of.
import 'dart:io';

import 'package:flutter/foundation.dart';

abstract final class Os {
  static bool get isMacOS => !kIsWeb && Platform.isMacOS;
  static bool get isWindows => !kIsWeb && Platform.isWindows;
  static bool get isLinux => !kIsWeb && Platform.isLinux;
  static bool get isIOS => !kIsWeb && Platform.isIOS;
  static bool get isAndroid => !kIsWeb && Platform.isAndroid;
  static String get pathSeparator => kIsWeb ? '/' : Platform.pathSeparator;
  static Map<String, String> get environment => kIsWeb ? const {} : Platform.environment;

  /// Whether shortcuts go by ⌘ rather than Ctrl: a Mac, also in its browser.
  static bool get macKeys => kIsWeb ? defaultTargetPlatform == TargetPlatform.macOS : Platform.isMacOS;
}

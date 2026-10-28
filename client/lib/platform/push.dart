// APNs registration on iOS through a small platform channel implemented in
// ios/Runner/AppDelegate.swift. Other platforms have no push support.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class PushToken {
  PushToken(this.token, this.sandbox);
  final String token;
  final bool sandbox;
}

abstract final class PushRegistration {
  static const _channel = MethodChannel('remote_cl/push');

  /// Asks for permission and returns the device token, or null when push
  /// is unavailable or declined.
  static Future<PushToken?> token() async {
    if (kIsWeb || !Platform.isIOS) return null;
    try {
      final t = await _channel.invokeMethod<String>('register');
      if (t == null || t.isEmpty) return null;
      // Debug builds are signed for the APNs sandbox.
      return PushToken(t, kDebugMode);
    } on PlatformException catch (e) {
      debugPrint('push registration failed: ${e.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}

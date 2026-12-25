import 'package:package_info_plus/package_info_plus.dart';

/// The app's own version, as the build was given it (scripts/app_version.sh)
/// and the system shows it; the server's is ServerInfo.version.
abstract final class AppVersion {
  /// Such as "0.8.48 (848)"; empty until [load], or where it cannot be read.
  static String text = '';

  /// Such as "0.8.48", as releases are named; empty like [text].
  static String name = '';

  static Future<void> load() async {
    try {
      final info = await PackageInfo.fromPlatform();
      name = info.version;
      text = info.buildNumber.isEmpty ? info.version : '${info.version} (${info.buildNumber})';
    } catch (_) {
      // Only shown to the user: the app runs the same without it.
    }
  }
}

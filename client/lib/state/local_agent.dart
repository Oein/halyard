// The local sailboat as a LaunchAgent (macOS). launchd runs it in the login
// session and ends it with that session. A sailboat the app only detaches
// outlives a logout, and what it starts then cannot reach the session's
// services (Metal's shader compiler, computer use).
import 'dart:io';

abstract final class LocalAgent {
  static const label = 'dev.remotecl.remoteCl.sailboat';

  static File get _file => File('${Platform.environment['HOME']}/Library/LaunchAgents/$label.plist');

  /// The LaunchAgent that runs [program] with [environment]. No KeepAlive: the
  /// app stops sailboat to change its settings and to update it, and starts it
  /// again itself.
  static String plist(List<String> program, Map<String, String> environment) {
    String text(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
    String string(String s) => '<string>${text(s)}</string>';
    return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>${string(label)}
  <key>ProgramArguments</key>
  <array>${program.map(string).join()}</array>
  <key>EnvironmentVariables</key>
  <dict>${environment.entries.map((e) => '<key>${text(e.key)}</key>${string(e.value)}').join()}</dict>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>SoftResourceLimits</key>
  <dict><key>NumberOfFiles</key><integer>10240</integer></dict>
  <key>AssociatedBundleIdentifiers</key><string>dev.remotecl.remoteCl</string>
</dict>
</plist>
''';
  }

  static Future<ProcessResult> _launchctl(List<String> args) =>
      Process.run('/bin/launchctl', args).timeout(const Duration(seconds: 15));

  /// Loads the agent afresh, which starts it. Call it only while sailboat is
  /// not serving: unloading ends the one launchd runs. False if launchd would
  /// not take it (no login session, or turned off in Login Items).
  static Future<bool> start(List<String> program, Map<String, String> environment) async {
    try {
      final uid = '${(await Process.run('/usr/bin/id', ['-u'])).stdout}'.trim();
      await _file.parent.create(recursive: true);
      await _file.writeAsString(plist(program, environment), flush: true);
      await _launchctl(['bootout', 'gui/$uid/$label']);
      // bootout returns before the job is gone, and bootstrap fails until it is.
      for (var i = 0; i < 20; i++) {
        if ((await _launchctl(['bootstrap', 'gui/$uid', _file.path])).exitCode == 0) return true;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } catch (_) {}
    return false;
  }

  /// Keeps it from starting at later logins. What runs now goes on.
  static Future<void> remove() async {
    if (await _file.exists()) await _file.delete();
  }
}

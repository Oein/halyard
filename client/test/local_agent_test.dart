import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/state/local_agent.dart';

void main() {
  test('the LaunchAgent escapes what it is given and stays in the login session', () {
    final p = LocalAgent.plist(
      ['/bin/zsh', '-lc', r'exec "$0" serve >>"$1" 2>&1', '/A&B/<sailboat>'],
      {'PATH': '/a&b:/usr/bin'},
    );
    expect(p, contains(r'<string>exec "$0" serve &gt;&gt;"$1" 2&gt;&amp;1</string>'));
    expect(p, contains('<string>/A&amp;B/&lt;sailboat&gt;</string>'));
    expect(p, contains('<key>PATH</key><string>/a&amp;b:/usr/bin</string>'));
    expect(p, contains('<key>LimitLoadToSessionType</key><string>Aqua</string>'));
    expect(p, isNot(contains('KeepAlive')));
  });
}

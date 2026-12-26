import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, ServerProfile profile)
    : super(profile: profile, identity: key, deviceName: 'test', onProfileChanged: () async {});

  String digest = 'initial';
  bool installed = true;
  final calls = <Object?>[];

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    switch (method) {
      case 'plugin.list':
        return {
          'plugins': [
            {
              'apiVersion': 1,
              'id': 'custom',
              'digest': digest,
              'agents': [
                {'id': 'custom.agent', 'installed': installed, 'replaces': 'claude'},
              ],
              'actions': ['list'],
            },
          ],
        };
      case 'agent.list':
        return [
          {'id': 'claude', 'installed': true},
        ];
      case 'plugin.call':
        calls.add(params);
        return <String, dynamic>{'ok': true};
      default:
        return [];
    }
  }
}

ServerProfile _profile() =>
    ServerProfile(serverId: 'test', name: 'test', url: 'https://example.org', serverKey: Uint8List(32));

void main() {
  test('plugin activation follows local server profile and exact package digest', () async {
    final key = await DhKeyPair.generate();
    final conn = _Conn(key, _profile());
    await conn.refresh();
    expect(conn.enabledPlugins, isEmpty);
    expect(conn.installedAgents.single.id, 'claude');
    await expectLater(conn.pluginCall('custom', 'list', {}), throwsStateError);
    await conn.setPluginEnabled(conn.plugins.single, true);
    expect(conn.installedAgents.single.id, 'custom.agent');
    expect(conn.preferredAgent('claude'), 'custom.agent');
    await expectLater(conn.pluginCall('custom', 'missing', {}), throwsStateError);
    expect(await conn.pluginCall('custom', 'list', {}), {'ok': true});
    expect(conn.calls.single, {'id': 'custom', 'digest': 'initial', 'action': 'list', 'input': {}});

    final restored = _Conn(key, ServerProfile.fromJson(conn.profile.toJson()));
    await restored.refresh();
    expect(restored.enabledPlugins, hasLength(1));
    restored.installed = false;
    await restored.refresh();
    expect(restored.installedAgents.single.id, 'claude');
    restored.installed = true;
    restored.digest = 'changed';
    await restored.refresh();
    expect(restored.enabledPlugins, isEmpty);
    expect(restored.installedAgents.single.id, 'claude');
    await expectLater(restored.createSession(agent: 'custom.agent'), throwsStateError);

    await conn.setPluginEnabled(conn.plugins.single, false);
    expect(conn.profile.toJson(), isNot(contains('pluginDigests')));
    expect(conn.installedAgents.single.id, 'claude');
    await expectLater(conn.pluginCall('custom', 'list', {}), throwsStateError);
  });
}

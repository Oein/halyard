import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';

void main() {
  test('a killed or stopped agent is stopped, not running or done', () {
    AgentInfo of(Map<String, dynamic> j) => AgentInfo.fromJson({'id': 'a1', ...j});
    expect(of({'running': true}).stopped, isFalse);
    expect(of({'running': false, 'status': 'completed'}).stopped, isFalse);
    expect(of({'running': false, 'status': 'killed'}).stopped, isTrue);
    expect(of({'running': false, 'status': 'failed'}).failed, isTrue);
    expect(of({'running': false, 'status': 'stopped'}).stopped, isTrue);
  });
}

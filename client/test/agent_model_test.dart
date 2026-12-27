import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';

void main() {
  test("an agent's model is named as the app names models", () {
    for (final (id, name) in [
      ('claude-opus-5-6', 'Opus 5.6'),
      ('claude-opus-5-6[1m]', 'Opus 5.6'),
      ('claude-haiku-4-5-20251001', 'Haiku 4.5'),
      ('claude-sonnet-4-20250514', 'Sonnet 4'),
      ('us.anthropic.claude-opus-5-6-v1:0', 'Opus 5.6'),
      ('sonnet', 'Sonnet'),
      ('gpt-6.2-sol', 'GPT-6.2-Sol'),
      ('claude-3-5-sonnet-20241022', 'claude-3-5-sonnet-20241022'),
      ('my/model-1', 'my/model-1'),
    ]) {
      expect(AgentInfo.fromJson({'id': 'a', 'model': id}).modelName, name);
    }
    expect(AgentInfo.fromJson({'id': 'a'}).modelName, isNull);
  });
}

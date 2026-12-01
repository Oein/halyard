import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/session_view.dart';

void main() {
  test('a Codex session tells its model, context tokens, efforts and models', () {
    final info = SessionInfo.fromJson({
      'id': 's1',
      'cwd': '/w',
      'title': 't',
      'state': 'idle',
      'agent': 'codex',
      'model': 'gpt-6.2-sol',
      'effort': 'medium',
      'status': {
        'model': {'id': 'gpt-6.2-sol', 'display_name': 'GPT-6.2-Sol'},
        'context_window': {
          'used_percentage': 1.4,
          'context_window_size': 475000,
          'current_tokens': 18796,
          'total_tokens': 166219,
        },
        'effort': 'medium',
      },
      'efforts': ['auto', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra'],
      'models': [
        {
          'id': 'gpt-6.2-sol',
          'name': 'GPT-6.2-Sol',
          'description': 'Fast, go-to model.',
          'efforts': ['low', 'medium', 'ultra'],
          'defaultEffort': 'low',
        },
        {'id': 'gpt-6-luna', 'name': ''},
      ],
    });
    expect(info.contextTokens, 18796);
    expect(info.contextSize, 475000);
    expect(info.contextPercent, closeTo(1.4, 0.01));
    expect(info.modelName, 'GPT-6.2-Sol');
    expect(info.efforts, ['auto', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra']);
    expect(info.models.map((m) => m.id), ['gpt-6.2-sol', 'gpt-6-luna']);
    expect(info.models.first.description, 'Fast, go-to model.');
    expect(info.models.first.efforts, ['low', 'medium', 'ultra']);
    expect(info.models.first.defaultEffort, 'low');
    expect(info.models.last.name, 'gpt-6-luna', reason: 'no name: its id');
  });

  test('Claude Code’s status leaves the tokens to the percent', () {
    final info = SessionInfo.fromJson({
      'id': 's2',
      'cwd': '/w',
      'title': 't',
      'state': 'idle',
      'status': {
        'context_window': {'used_percentage': 10, 'context_window_size': 200000},
      },
    });
    expect(info.contextTokens, isNull);
    expect(info.efforts, isNull);
    expect(info.models, isEmpty);
  });

  test('the effort popup lists the server’s levels, ultra among them', () {
    final codex = effortItems(['auto', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra']);
    expect(codex.map((e) => e.$1), contains('ultra'));
    expect(codex.firstWhere((e) => e.$1 == 'ultra').$2, '울트라');
    expect(codex.first.$1, 'auto');
    // Without a list from the server: Claude Code's levels, no ultra.
    final claude = effortItems(null);
    expect(claude.map((e) => e.$1), ['auto', 'low', 'medium', 'high', 'xhigh', 'max']);
    // A level the app has no name for shows as is.
    expect(effortItems(['auto', 'minimal']).last, ('minimal', 'minimal', ''));
  });
}

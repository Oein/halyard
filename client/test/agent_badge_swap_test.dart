import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/app.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/app_state.dart';
import 'package:remote_cl/ui/account_badge.dart';
import 'package:remote_cl/ui/agent_icon.dart';
import 'package:remote_cl/ui/theme.dart';

class _Kv implements KeyValueStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  testWidgets('the badge and the agent icon change places, at the same layout size, and it is kept', (tester) async {
    final kv = _Kv();
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final app = (await tester.runAsync(() => AppState.forTest(AppStorage(kv), key)))!;
    expect(app.swapAccountBadge, isFalse);

    for (final size in [11.0, 14.0, 18.0]) {
      for (final badge in ['M', '개인', '🏠', 'icon:work', 'icon:future']) {
        app.setSwapAccountBadge(false);
        await tester.pumpWidget(
          AppScope(
            state: app,
            child: MaterialApp(
              theme: buildTheme(Brightness.dark),
              home: Center(child: AgentIcon('claude', size: size, badge: badge, badgeLabel: 'Work')),
            ),
          ),
        );
        final icon = find.byType(AgentIcon);
        final mark = find.byType(AccountBadgeMark);
        expect(tester.getSize(icon), Size.square(size));
        expect(tester.getSize(mark).height, AccountBadgeMark.heightFor(size));
        expect(tester.getRect(mark).top, lessThan(tester.getRect(icon).top));

        app.setSwapAccountBadge(true);
        await tester.pump();
        expect(tester.getSize(icon), Size.square(size));
        // The badge fills the icon; the agent's (its image, or the robot
        // where that does not load) is past the top right corner.
        expect(tester.getRect(mark), tester.getRect(icon));
        final agent = find.byType(Image);
        expect(tester.getRect(agent).top, lessThan(tester.getRect(icon).top));
        expect(tester.getRect(agent).right, greaterThan(tester.getRect(icon).right));
        expect(tester.takeException(), isNull);
      }
    }
    expect(kv.values['pref:swapAccountBadge'], 'true');
    final again = (await tester.runAsync(() => AppState.forTest(AppStorage(kv), key)))!;
    expect(again.swapAccountBadge, isTrue);

    // Without a badge it looks as it did.
    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(theme: buildTheme(Brightness.dark), home: const Center(child: AgentIcon('claude', size: 14))),
      ),
    );
    expect(find.byType(AccountBadgeMark), findsNothing);
    expect(tester.getSize(find.byType(Image)).width, lessThanOrEqualTo(14));
  });
}

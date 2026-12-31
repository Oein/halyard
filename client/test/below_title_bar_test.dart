import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/ui/desktop_chrome.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/widgets.dart';

void main() {
  testWidgets('a full page\'s app bar sits under the window\'s title bar', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async => call.method == 'isMaximized' ? false : null,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(appBar: belowTitleBar(AppBar(title: const Text('page')))),
      ),
    );
    expect(tester.getTopLeft(find.byType(AppBar)).dy, isDesktop ? titleBarHeight : 0);
    expect(tester.takeException(), isNull);
  });
}

import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/theme.dart';

// A 1x1 transparent PNG.
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

/// Rebuilds its child on hover, as a chat row does for its rewind button.
class _HoverRow extends StatefulWidget {
  const _HoverRow({required this.child});
  final Widget Function(bool hover) child;
  @override
  State<_HoverRow> createState() => _HoverRowState();
}

class _HoverRowState extends State<_HoverRow> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hover = true),
    onExit: (_) => setState(() => _hover = false),
    child: widget.child(_hover),
  );
}

void main() {
  testWidgets('external opening still works when the preview is too large', (
    tester,
  ) async {
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAttachment(
                context,
                'large.txt',
                () async => throw const FileTooLarge(40 << 20),
                openOutside: (_) async {
                  opened++;
                },
              ),
              child: const Text('Preview'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    expect(find.text('미리 보기에는 너무 큰 파일입니다'), findsOneWidget);
    await tester.tap(find.byTooltip('다른 앱으로 열기'));
    await tester.pumpAndSettle();
    expect(opened, 1);
  });

  test("the preview limit is the server's, 32 MiB from an older one, none at 0", () {
    ServerInfo info(Object? mb) => ServerInfo.fromJson({'previewLimitMB': ?mb});
    expect(info(null).previewLimit, 32 << 20);
    expect(info(100).previewLimit, 100 << 20);
    expect(info(0).previewLimit, isNull);
  });

  testWidgets('a thumbnail fetches once, through hover rebuilds and being built again', (tester) async {
    var loads = 0;
    Future<Uint8List> load() async {
      loads++;
      return _png;
    }

    Widget app({Key? key}) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: _HoverRow(
          child: (hover) => Column(
            children: [
              Text(hover ? 'hovered' : 'still'),
              FileThumb(key: key, name: 'shot.png', cacheKey: 'attachment:a1', load: load),
            ],
          ),
        ),
      ),
    );
    await tester.pumpWidget(app());
    await tester.pump();
    expect(loads, 1);
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: tester.getCenter(find.byType(FileThumb)));
    await tester.pump();
    expect(find.text('hovered'), findsOneWidget);
    await g.moveTo(Offset.zero);
    await tester.pump();
    await g.moveTo(tester.getCenter(find.byType(FileThumb)));
    await tester.pump();
    expect(loads, 1, reason: 'hover rebuilds keep the fetch');
    // Built anew (a new key: a new State): the cached bytes, no new fetch.
    await tester.pumpWidget(app(key: const ValueKey('again')));
    expect(loads, 1);
    expect(find.byType(Image), findsOneWidget, reason: 'shown at once, no empty frame');
    await g.removePointer();
  });

  testWidgets('a failed fetch is tried again by the next thumbnail', (tester) async {
    var loads = 0;
    Future<Uint8List> load() async {
      loads++;
      if (loads == 1) throw StateError('offline');
      return _png;
    }

    Widget app(Key key) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: FileThumb(key: key, name: 'x.png', cacheKey: 'read:/tmp/x.png', load: load),
      ),
    );
    await tester.pumpWidget(app(const ValueKey(1)));
    await tester.pump();
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    await tester.pumpWidget(app(const ValueKey(2)));
    await tester.pump();
    await tester.pump();
    expect(loads, 2);
    expect(find.byType(Image), findsOneWidget);
  });
}

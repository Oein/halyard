// A prompt sent with many images (a phone's photo picker returns as many as
// were selected). The strip under the prompt should stay bounded: a handful
// of thumbnails and a "more" control, not every thumbnail laid out (and
// fetched) at once in a tile thousands of pixels tall. Each thumbnail should
// also decode at thumbnail size (a ResizeImage / cacheWidth), not at the
// full resolution of a phone photo.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/ui/attachments.dart';
import 'package:remote_cl/ui/theme.dart';
import 'package:remote_cl/ui/timeline.dart';

void _size(WidgetTester tester, Size s, {double inset = 0}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = s;
  tester.view.viewInsets = FakeViewPadding(bottom: inset);
}

Future<Uint8List> _png(int w, int h) async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xff3366aa));
  final img = await rec.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

const _devices = {
  'phone': Size(390, 844),
  'phone with keyboard': Size(390, 844),
  'tablet': Size(820, 1180),
  'desktop': Size(1280, 800),
  'small desktop': Size(1000, 640),
};

void main() {
  testWidgets('a prompt with 150 images keeps a bounded strip and small decodes', (tester) async {
    addTearDown(tester.view.reset);
    final png = (await tester.runAsync(() => _png(1200, 900)))!;
    final failures = <String>[];
    for (final MapEntry(key: name, value: size) in _devices.entries) {
      final inset = name.contains('keyboard') ? 336.0 : 0.0;
      _size(tester, size, inset: inset);
      var fetches = 0;
      final attached = [
        for (var i = 0; i < 150; i++) 'Attached file: /tmp/uploads/${(i + 0x10000000).toRadixString(16)}-IMG_$i.jpg',
      ];
      final evs = [
        TimelineEvent(seq: 1, kind: EventKind.user, text: 'look at these\n${attached.join('\n')}', uuid: 'u1'),
        TimelineEvent(seq: 2, kind: EventKind.assistantText, text: 'MARKER reply', uuid: 'u2'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: AttachmentScope(
              load: (_) async {
                fetches++;
                return png;
              },
              child: ChatActions(
                onRewind: (_) async {},
                child: TimelineList(
                  items: buildItems(evs, const {}, running: false),
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump();

      final thumbs = find.byType(FileThumb).evaluate().length;
      final prompt = find.textContaining('look at these');
      final tile = find.ancestor(of: prompt, matching: find.byType(TimelineTile));
      final h = tile.evaluate().isEmpty ? double.infinity : tester.getSize(tile.first).height;
      final images = tester.widgetList<Image>(
        find.descendant(of: find.byType(FileThumb), matching: find.byType(Image)),
      );
      final full = images.where((i) => i.image is! ResizeImage).length;
      final visible = size.height - inset;
      // ignore: avoid_print
      print(
        '150 images on $name: ${thumbs} thumbs built, $fetches fetched, tile ${h.round()} px '
        '(visible ${visible.round()}), ${images.length} images, $full decoded at full size',
      );
      if (h > visible * 1.5) failures.add('$name: tile ${h.round()} px > 1.5x visible (${visible.round()})');
      if (thumbs > 24) failures.add('$name: $thumbs thumbnails built at once');
      if (fetches > 24) failures.add('$name: $fetches thumbnails fetched at once');
      if (full > 0) failures.add('$name: $full thumbnails decode at full resolution (no ResizeImage/cacheWidth)');
      await tester.pumpWidget(const SizedBox());
    }
    expect(failures, isEmpty);
  });
}

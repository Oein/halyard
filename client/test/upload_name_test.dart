import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/transfer.dart';

void main() {
  final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13]);
  test('a phone photo with no extension gets the one its content shows, and Hangul composed', () {
    const nfd = '스크린샷, 2026-12-02 오전 2.56.42';
    expect(uploadName(nfd, png), '스크린샷, 2026-12-02 오전 2.56.42.png');
    expect(uploadName('shot.PNG', png), 'shot.PNG');
    expect(uploadName('a.jpeg', [0xff, 0xd8, 0xff, 0xe0]), 'a.jpeg');
    expect(uploadName('doc', '%PDF-1.4'.codeUnits), 'doc.pdf');
    expect(uploadName('notes.txt', 'hello'.codeUnits), 'notes.txt');
    expect(uploadName('이미 조합됨.md', '# x'.codeUnits), '이미 조합됨.md');
  });

  test('content types from the first bytes', () {
    expect(sniffExtension(png), 'png');
    expect(sniffExtension([0, 0, 0, 0x18, ...'ftypheic'.codeUnits]), 'heic');
    expect(sniffExtension([0, 0, 0, 0x18, ...'ftypqt  '.codeUnits]), 'mov');
    expect(sniffExtension([...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WEBP'.codeUnits]), 'webp');
    expect(sniffExtension('plain'.codeUnits), isNull);
  });
}

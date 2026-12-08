import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/platform/downloads.dart';

void main() {
  test('a download never replaces a file: a taken name gets a number before its extension', () async {
    final dir = await Directory.systemTemp.createTemp('downloads_test');
    addTearDown(() => dir.delete(recursive: true));
    Uint8List bytes(String s) => Uint8List.fromList(s.codeUnits);
    String name(File f) => f.uri.pathSegments.last;

    final first = await Downloads.saveInto(dir, 'report.tar.gz', bytes('one'));
    final second = await Downloads.saveInto(dir, 'report.tar.gz', bytes('two'));
    final third = await Downloads.saveInto(dir, 'report.tar.gz', bytes('three'));
    expect(name(first), 'report.tar.gz');
    expect(name(second), 'report.tar (1).gz');
    expect(name(third), 'report.tar (2).gz');
    expect(await first.readAsString(), 'one');
    expect(await second.readAsString(), 'two');
    expect(await third.readAsString(), 'three');

    // No extension to keep at the end: a dotfile, a bare name.
    await Downloads.saveInto(dir, '.bashrc', bytes('a'));
    expect(name(await Downloads.saveInto(dir, '.bashrc', bytes('b'))), '.bashrc (1)');
    await Downloads.saveInto(dir, 'Makefile', bytes('a'));
    expect(name(await Downloads.saveInto(dir, 'Makefile', bytes('b'))), 'Makefile (1)');
  });

  test('a name from the server stays inside the folder', () async {
    final dir = await Directory.systemTemp.createTemp('downloads_test');
    addTearDown(() => dir.delete(recursive: true));
    final file = await Downloads.saveInto(dir, '../../etc/passwd', Uint8List(1));
    expect(file.parent.path, dir.path);
    expect(file.uri.pathSegments.last, '.._.._etc_passwd');
    expect(Downloads.safeName('a\\b\nc'), 'a_b_c');
    expect(Downloads.safeName(''), 'download');
    expect(Downloads.safeName('..'), 'download');
  });

  test('the Files app is opened at the folder a download went to, whatever is in its name', () {
    expect(
      '${Downloads.filesAppUri('/var/mobile/Containers/Data/Application/AB-CD/Documents/새 폴더 #1')}',
      'shareddocuments:///var/mobile/Containers/Data/Application/AB-CD/Documents/%EC%83%88%20%ED%8F%B4%EB%8D%94%20%231',
    );
  });
}

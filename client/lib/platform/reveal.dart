// Opening a folder of the server's in this computer's file manager: only
// when the server is this computer (the local sailboat), whose paths are ours.
import 'dart:io';

import 'package:flutter/foundation.dart';

/// The file manager's name, for "Open in …"; null where there is none to
/// open (a phone, the web).
String? get fileManagerName {
  if (kIsWeb) return null;
  if (Platform.isMacOS) return 'Finder';
  if (Platform.isWindows) return '탐색기';
  if (Platform.isLinux) return '파일 관리자';
  return null;
}

/// Opens [path] in the file manager; false when it is not there.
Future<bool> revealFolder(String path) async {
  if (fileManagerName == null) return false;
  if (!Directory(path).existsSync() && !File(path).existsSync()) return false;
  if (Platform.isMacOS) {
    // A file is shown selected in its folder; a folder opens.
    final r = await Process.run('open', [if (File(path).existsSync()) '-R', path]);
    return r.exitCode == 0;
  }
  if (Platform.isWindows) {
    // explorer exits 1 even when it opened the window.
    await Process.run('explorer', [path]);
    return true;
  }
  final r = await Process.run('xdg-open', [path]);
  return r.exitCode == 0;
}

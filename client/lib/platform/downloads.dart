// Saving a file from the server straight into this device's Downloads
// folder, the way a browser does: no dialog to answer for each file.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'reveal.dart';

/// A file saved to the Downloads folder.
class SavedDownload {
  const SavedDownload(this.name, {this.path});

  /// The name it got there: not the one asked for when that was taken.
  final String name;

  /// Where it is, on a computer; a phone only says which folder.
  final String? path;
}

class Downloads {
  static const _channel = MethodChannel('remote_cl/downloads');

  /// Replaced in tests.
  static Future<SavedDownload?> Function(String name, Uint8List bytes) save = _save;

  /// Saves [bytes] as [name] in the system's Downloads folder. Null where
  /// the app has no such folder to write to without asking (iOS, Android 9
  /// and older): the caller asks where to save instead.
  static Future<SavedDownload?> _save(String name, Uint8List bytes) async {
    if (kIsWeb) return null;
    if (Platform.isAndroid) {
      // The public Downloads collection, through MediaStore: no permission
      // to ask for from Android 10 on.
      final saved = await _channel.invokeMethod<String>('save', {'name': safeName(name), 'bytes': bytes});
      return saved == null ? null : SavedDownload(saved);
    }
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      final dir = await getDownloadsDirectory();
      if (dir == null) return null;
      final file = await saveInto(dir, name, bytes);
      return SavedDownload(file.uri.pathSegments.last, path: file.path);
    }
    return null;
  }

  /// Shows [saved] in the file manager: selected in its folder where the
  /// file manager can do that, else the folder.
  static Future<bool> reveal(SavedDownload saved) async {
    final path = saved.path;
    if (path == null) return false;
    return revealFolder(Platform.isMacOS ? path : File(path).parent.path);
  }

  /// Writes [bytes] into [dir] as [name], or as "name (1).ext" and so on
  /// when that is taken: a download never replaces a file.
  static Future<File> saveInto(Directory dir, String name, Uint8List bytes) async {
    await dir.create(recursive: true);
    final safe = safeName(name);
    // ".bashrc" and "Makefile" have no extension to keep at the end.
    final dot = safe.lastIndexOf('.');
    final stem = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    for (var n = 0; ; n++) {
      final file = File('${dir.path}${Platform.pathSeparator}${n == 0 ? safe : '$stem ($n)$ext'}');
      try {
        // Fails when it is there already, whoever made it in the meantime.
        await file.create(exclusive: true);
      } on PathExistsException {
        continue;
      }
      try {
        await file.writeAsBytes(bytes);
      } catch (_) {
        // Not half a file left behind under the name asked for.
        try {
          await file.delete();
        } catch (_) {}
        rethrow;
      }
      return file;
    }
  }

  /// [name] as a file name any of these systems takes: the server's file
  /// may be named what this one does not allow.
  static String safeName(String name) {
    var safe = name.replaceAll(RegExp(r'[/\\\x00-\x1f]'), '_');
    if (!kIsWeb && Platform.isWindows) {
      safe = safe.replaceAll(RegExp(r'[<>:"|?*]'), '_').replaceAll(RegExp(r'[. ]+$'), '');
    }
    return safe.isEmpty || safe == '.' || safe == '..' ? 'download' : safe;
  }
}

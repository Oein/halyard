// Saving a file from the server straight into this device's Downloads
// folder, the way a browser does: no dialog to answer for each file. On
// iOS that folder is the app's own in the Files app.
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'browser_download.dart';
import 'reveal.dart';
import 'os.dart';

/// A file saved to the Downloads folder.
class SavedDownload {
  const SavedDownload(this.name, {this.path, this.contentUri});

  /// The name it got there: not the one asked for when that was taken.
  final String name;

  /// Where it is, on a computer or an iPhone; Android only says which
  /// folder.
  final String? path;
  final String? contentUri;
}

class Downloads {
  static const _channel = MethodChannel('remote_cl/downloads');

  /// Replaced in tests.
  static Future<SavedDownload?> Function(String name, Uint8List bytes) save = _save;

  /// What the folder downloads go to is called, for "saved to …".
  static String get folderName => !kIsWeb && Os.isIOS ? '파일 앱의 Halyard 폴더' : '다운로드 폴더';

  /// The folder downloads go to, where it is one the app writes files to
  /// itself: Downloads on a computer, and on iOS the app's Documents, which
  /// the Files app shows under "On My iPhone" (see Info.plist).
  static Future<Directory?> _folder() async {
    if (Os.isIOS) return getApplicationDocumentsDirectory();
    if (Os.isMacOS || Os.isWindows || Os.isLinux) return getDownloadsDirectory();
    return null;
  }

  /// Saves [bytes] as [name] in the system's Downloads folder. Null where
  /// the app has no such folder to write to without asking (Android 9 and
  /// older): the caller asks where to save instead.
  static Future<SavedDownload?> _save(String name, Uint8List bytes) async {
    if (kIsWeb) {
      final safe = safeName(name);
      browserDownload(safe, bytes);
      return SavedDownload(safe);
    }
    if (Os.isAndroid) {
      // The public Downloads collection, through MediaStore: no permission
      // to ask for from Android 10 on.
      final saved = await _channel.invokeMapMethod<String, String>('save', {'name': safeName(name), 'bytes': bytes});
      return saved == null ? null : SavedDownload(saved['name']!, contentUri: saved['uri']);
    }
    final dir = await _folder();
    if (dir == null) return null;
    return _saved(dir, await saveInto(dir, name, bytes));
  }

  /// Replaced in tests.
  static Future<SavedDownload?> Function(String name, File file) saveFile = _saveFile;

  /// Moves [file], a finished download of the app's own, into the system's
  /// Downloads folder as [name]: a large one is never read into memory to
  /// get there. Null, with the file left where it is, where the app has no
  /// such folder to write to without asking.
  static Future<SavedDownload?> _saveFile(String name, File file) async {
    if (kIsWeb) return null;
    if (Os.isAndroid) {
      // Copied there by the system's side, stream to stream.
      final saved = await _channel.invokeMapMethod<String, String>('saveFile', {'name': safeName(name), 'path': file.path});
      if (saved == null) return null;
      try {
        await file.delete();
      } catch (_) {}
      return SavedDownload(saved['name']!, contentUri: saved['uri']);
    }
    final dir = await _folder();
    if (dir == null) return null;
    return _saved(dir, await moveInto(dir, name, file));
  }

  /// [file], now in [dir]. On iOS neither goes into the device's backups,
  /// to iCloud or a computer: a download is the server's file, there to be
  /// had again, and would take the room of what is not. The folder is
  /// marked for what is put in it later, and the file for itself.
  static Future<SavedDownload> _saved(Directory dir, File file) async {
    if (Os.isIOS) {
      try {
        await _channel.invokeMethod<void>('keepFromBackup', {
          'paths': [dir.path, file.path],
        });
      } catch (_) {
        // Saved all the same.
      }
    }
    return SavedDownload(file.uri.pathSegments.last, path: file.path);
  }

  /// Prompts for a destination when the system Downloads folder is unavailable.
  static Future<bool> saveWithPicker(String name, Uint8List bytes) async {
    final safe = safeName(name);
    final saved = await FilePicker.saveFile(fileName: safe, bytes: bytes);
    if (saved == null) return false;
    if (!kIsWeb && Os.isAndroid) {
      // The Android picker can return a document path without its content URI.
      await SharePlus.instance.share(ShareParams(files: [XFile.fromData(bytes, name: safe)]));
    }
    return true;
  }

  /// Opens the Android share sheet for a file saved in Downloads.
  static Future<void> shareSaved(String? uri) async {
    if (kIsWeb || !Os.isAndroid || uri == null || Uri.tryParse(uri)?.scheme != 'content') return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    await _channel.invokeMethod<void>('share', {'uri': uri});
  }

  /// Shows [saved] in the file manager: selected in its folder where the
  /// file manager can do that, else the folder.
  static Future<bool> reveal(SavedDownload saved) async {
    final path = saved.path;
    if (path == null) return false;
    if (Os.isIOS) {
      try {
        return await launchUrl(filesAppUri(File(path).parent.path), mode: LaunchMode.externalApplication);
      } catch (_) {
        return false;
      }
    }
    return revealFolder(Os.isMacOS ? path : File(path).parent.path);
  }

  /// What opens the iOS Files app at [dir], a folder it shows.
  static Uri filesAppUri(String dir) => Uri(scheme: 'shareddocuments', host: '', path: dir);

  /// Writes [bytes] into [dir] as [name], or as "name (1).ext" and so on
  /// when that is taken: a download never replaces a file.
  static Future<File> saveInto(Directory dir, String name, Uint8List bytes) =>
      _into(dir, name, (file) => file.writeAsBytes(bytes));

  /// Moves [from] into [dir] under a name found the same way.
  static Future<File> moveInto(Directory dir, String name, File from) => _into(dir, name, (file) async {
    try {
      await from.rename(file.path);
    } on FileSystemException {
      // Another disk than the one it was downloaded to.
      await from.copy(file.path);
      await from.delete();
    }
  });

  static Future<File> _into(Directory dir, String name, Future<void> Function(File file) fill) async {
    await dir.create(recursive: true);
    final safe = safeName(name);
    // ".bashrc" and "Makefile" have no extension to keep at the end.
    final dot = safe.lastIndexOf('.');
    final stem = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    for (var n = 0; ; n++) {
      final file = File('${dir.path}${Os.pathSeparator}${n == 0 ? safe : '$stem ($n)$ext'}');
      try {
        // Fails when it is there already, whoever made it in the meantime.
        await file.create(exclusive: true);
      } on PathExistsException {
        continue;
      }
      try {
        await fill(file);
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
    if (!kIsWeb && Os.isWindows) {
      safe = safe.replaceAll(RegExp(r'[<>:"|?*]'), '_').replaceAll(RegExp(r'[. ]+$'), '');
    }
    return safe.isEmpty || safe == '.' || safe == '..' ? 'download' : safe;
  }
}

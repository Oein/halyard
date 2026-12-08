// What has arrived of a download, kept in a file as it comes: a large one
// never sits whole in memory, and one that broke off (the connection gone
// for long, the app closed) goes on from there the next time the file is
// asked for.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// A file downloaded: in [file], which is then the caller's to move or
/// delete, or in memory as [bytes] where nothing is kept on disk.
class Downloaded {
  Downloaded.file(File this.file, this.length) : bytes = null;
  Downloaded.bytes(Uint8List this.bytes) : file = null, length = bytes.length;

  final File? file;
  final Uint8List? bytes;
  final int length;

  Future<Uint8List> read() async => bytes ?? await file!.readAsBytes();

  /// Removes the file, once it is saved elsewhere or not wanted.
  Future<void> discard() async {
    try {
      await file?.delete();
    } catch (_) {}
  }
}

class DownloadPart {
  DownloadPart._(this._dir, this._key, this._file, this.length, this.size, this.modTime);

  /// Where the parts are kept: with the app's caches, which the system may
  /// clear when it runs out of room. Null where nothing is kept. Replaced
  /// in tests.
  static Future<Directory?> Function() folder = _folder;

  static Future<Directory?> _folder() async {
    if (kIsWeb || Platform.environment.containsKey('FLUTTER_TEST')) return null;
    return Directory('${(await getApplicationCacheDirectory()).path}${Platform.pathSeparator}downloads');
  }

  /// How long a part waits for its download to be asked for again.
  static const keptFor = Duration(days: 3);

  /// Those a download is writing to now.
  static final _open = <String>{};

  final Directory _dir;
  final String _key;
  File? _file;
  RandomAccessFile? _out;

  /// How much of the file is here.
  int length;

  /// The server's file these bytes are of: its size and when it last
  /// changed. A part goes on only for the same file.
  int size;
  int? modTime;

  /// "key.size.modTime.part": what it is of is in its name, so nothing
  /// beside it can come apart from it.
  static (String, int, int)? _parse(String name) {
    final f = name.split('.');
    if (f.length != 4 || f[3] != 'part') return null;
    final size = int.tryParse(f[1]), mod = int.tryParse(f[2]);
    return size == null || mod == null ? null : (f[0], size, mod);
  }

  static String _name(FileSystemEntity f) => f.uri.pathSegments.last;

  /// The part for [path] on [server], with what is kept of it from before.
  /// Null where parts are not kept. Fails while the same file is already
  /// being downloaded.
  static Future<DownloadPart?> open(String server, String path) async {
    final Directory? dir;
    try {
      dir = await folder();
    } catch (_) {
      return null;
    }
    if (dir == null) return null;
    final sum = await Sha256().hash(utf8.encode('$server\n$path'));
    final key = sum.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    if (!_open.add(key)) throw StateError('이미 내려받고 있는 파일입니다');
    try {
      await dir.create(recursive: true);
      File? kept;
      var length = 0, size = 0;
      int? modTime;
      await for (final f in dir.list()) {
        final of = _parse(_name(f));
        if (f is! File || of == null || of.$1 != key) continue;
        final n = await f.length();
        // One at most, of a file that can be told from a later one.
        if (kept != null || n == 0 || n > of.$2 || of.$3 == 0) {
          await f.delete();
          continue;
        }
        kept = f;
        length = n;
        size = of.$2;
        modTime = of.$3;
      }
      return DownloadPart._(dir, key, kept, length, size, modTime);
    } catch (_) {
      // A disk that cannot be written: the download stays in memory.
      _open.remove(key);
      return null;
    }
  }

  /// Starts over, for the file of [size] bytes last changed at [modTime].
  Future<void> begin(int size, int? modTime) async {
    await drop();
    this.size = size;
    this.modTime = modTime;
    _file = File('${_dir.path}${Platform.pathSeparator}$_key.$size.${modTime ?? 0}.part');
    _out = await _file!.open(mode: FileMode.write);
  }

  Future<void> add(List<int> data) async {
    final out = _out ??= await _file!.open(mode: FileMode.append);
    await out.writeFrom(data);
    length += data.length;
  }

  /// Removes what is kept.
  Future<void> drop() async {
    final out = _out, file = _file;
    _out = null;
    _file = null;
    length = 0;
    await out?.close();
    try {
      await file?.delete();
    } on FileSystemException {
      // gone already
    }
  }

  /// The whole file, which is the caller's from here on.
  Future<File> finish() async {
    final out = _out, file = _file!;
    _out = null;
    _file = null;
    await out?.close();
    _open.remove(_key);
    return file;
  }

  /// Ends a download that did not get to [finish]: what has come is kept
  /// for the next time, unless it is to be [discard]ed or could not be
  /// told from another version of the file then.
  Future<void> close({bool discard = false}) async {
    if (!_open.remove(_key)) return;
    if (discard || length == 0 || modTime == null) return drop();
    final out = _out;
    _out = null;
    await out?.close();
  }

  /// Removes the parts no one came back for.
  static Future<void> sweep() async {
    try {
      final dir = await folder();
      if (dir == null || !await dir.exists()) return;
      final before = DateTime.now().subtract(keptFor);
      await for (final f in dir.list()) {
        final of = _parse(_name(f));
        if (f is! File || (of != null && _open.contains(of.$1))) continue;
        if (of == null || (await f.lastModified()).isBefore(before)) await f.delete();
      }
    } catch (e) {
      debugPrint('download parts: $e');
    }
  }
}

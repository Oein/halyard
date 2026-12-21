// Sending files in pieces, so a large one never sits whole in memory.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import '../platform/os.dart';

/// A file to send: read as a stream, so a large one never sits whole in
/// memory.
class UploadSource {
  UploadSource(this.name, this.length, this.open);

  UploadSource.bytes(this.name, Uint8List data) : length = (() async => data.length), open = (() => Stream.value(data));

  UploadSource.file(String path, {String? name})
    : name = name ?? path.split(Os.pathSeparator).last,
      length = File(path).length,
      open = (() => File(path).openRead());

  final String name;
  final Future<int> Function() length;
  final Stream<List<int>> Function() open;
}

/// A file larger than its reader would take: too large to preview.
class FileTooLarge implements Exception {
  const FileTooLarge(this.size);

  /// How large the file is.
  final int size;

  @override
  String toString() => '파일이 너무 커서 미리 볼 수 없습니다';
}

/// The file type its first bytes show, as an extension: phones hand over
/// photos and screenshots with no extension at all ("스크린샷, 2026-12-01
/// 오후 6.42.50"), which neither the app nor Claude would then take for
/// an image. Null for anything else.
String? sniffExtension(List<int> b) {
  bool at(int i, List<int> sig) {
    if (b.length < i + sig.length) return false;
    for (var k = 0; k < sig.length; k++) {
      if (b[i + k] != sig[k]) return false;
    }
    return true;
  }

  if (at(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return 'png';
  if (at(0, [0xff, 0xd8, 0xff])) return 'jpg';
  if (at(0, 'GIF8'.codeUnits)) return 'gif';
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) return 'webp';
  if (at(0, '%PDF-'.codeUnits)) return 'pdf';
  if (at(4, 'ftyp'.codeUnits)) {
    final brand = b.length >= 12 ? String.fromCharCodes(b.sublist(8, 12)) : '';
    if (const {'heic', 'heix', 'heim', 'heis', 'mif1', 'msf1'}.contains(brand)) return 'heic';
    if (brand == 'qt  ') return 'mov';
    if (brand.startsWith('M4A')) return 'm4a';
    return 'mp4';
  }
  if (at(0, 'ID3'.codeUnits) || at(0, [0xff, 0xfb])) return 'mp3';
  return null;
}

/// [name] as it is stored: Hangul composed (macOS and iOS hand names over
/// in decomposed jamo, which compare and search unlike what is typed), and
/// with the extension its content shows when it has none of that type.
String uploadName(String name, List<int> head) {
  name = composeHangul(name);
  final ext = sniffExtension(head);
  if (ext == null) return name;
  final dot = name.lastIndexOf('.');
  final has = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  const same = {
    'jpg': {'jpg', 'jpeg', 'jpe', 'jfif'},
    'heic': {'heic', 'heif', 'avif'},
    'mp4': {'mp4', 'm4v', 'mov', '3gp'},
    'mov': {'mov', 'mp4', 'qt'},
    'm4a': {'m4a', 'aac', 'mp4'},
  };
  if ((same[ext] ?? {ext}).contains(has)) return name;
  return '$name.$ext';
}

/// Composes decomposed Hangul (conjoining jamo, as NFD leaves it) into
/// syllables; everything else is kept as it is.
String composeHangul(String s) {
  final c = s.runes.toList();
  if (!c.any((r) => r >= 0x1100 && r <= 0x11ff)) return s;
  final out = <int>[];
  for (var i = 0; i < c.length; i++) {
    final l = c[i];
    if (l >= 0x1100 && l <= 0x1112 && i + 1 < c.length && c[i + 1] >= 0x1161 && c[i + 1] <= 0x1175) {
      var syl = 0xac00 + ((l - 0x1100) * 21 + (c[i + 1] - 0x1161)) * 28;
      i++;
      if (i + 1 < c.length && c[i + 1] >= 0x11a8 && c[i + 1] <= 0x11c2) {
        syl += c[i + 1] - 0x11a7;
        i++;
      }
      out.add(syl);
    } else if (l >= 0xac00 &&
        l <= 0xd7a3 &&
        (l - 0xac00) % 28 == 0 &&
        i + 1 < c.length &&
        c[i + 1] >= 0x11a8 &&
        c[i + 1] <= 0x11c2) {
      // A composed syllable followed by a lone final consonant.
      out.add(l + c[i + 1] - 0x11a7);
      i++;
    } else {
      out.add(l);
    }
  }
  return String.fromCharCodes(out);
}

/// The most one piece of an upload or download carries.
const transferPiece = 1 << 20;

/// A size as people read it: "812 B", "3.4 MB".
String formatSize(int n) => n < 1024
    ? '$n B'
    : n < 1 << 20
    ? '${(n / 1024).toStringAsFixed(1)} KB'
    : n < 1 << 30
    ? '${(n / (1 << 20)).toStringAsFixed(1)} MB'
    : '${(n / (1 << 30)).toStringAsFixed(2)} GB';

/// How far along a transfer is, and how fast it goes.
class TransferProgress {
  TransferProgress(this.done, this.total, {this.speed, double? fraction, this.waiting = false})
    : fraction = fraction ?? (total > 0 ? min(done / total, 1.0) : null);

  /// Bytes moved so far.
  final int done;

  /// Of how many; 0 when that is not known.
  final int total;

  /// Bytes a second over the last moments; null until there is one to tell.
  final double? speed;

  /// The part done, 0 to 1; null while the size is not known.
  final double? fraction;

  /// Whether it stands still for now: the connection is gone, and it goes
  /// on from here once that is back.
  final bool waiting;

  /// "12.3 MB / 45.0 MB · 2.1 MB/s", with what of it is known.
  String get label => [
    total > 0 ? '${formatSize(done)} / ${formatSize(total)}' : formatSize(done),
    if (waiting) '연결을 기다리는 중' else if (speed case final s?) '${formatSize(s.round())}/s',
  ].join(' · ');
}

/// Tells how far a transfer is as its pieces go by, with the speed of the
/// last few seconds: a stall or a burst shows, and one slow piece does not
/// make the number jump.
class TransferMeter {
  TransferMeter({Duration Function()? clock}) : _clock = clock ?? _stopwatch() {
    _marks.add((_clock(), 0));
  }

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// How far back the speed looks.
  static const window = Duration(seconds: 5);

  final Duration Function() _clock;

  /// When how many bytes were done.
  final _marks = <(Duration, int)>[];
  int _done = 0;
  int _total = 0;

  /// The transfer standing where it is, while its connection is gone.
  TransferProgress held() => TransferProgress(_done, _total, waiting: true);

  /// Going again after a wait, which is not counted into the speed; from
  /// [done] bytes when it starts over somewhere else.
  void resumed([int? done]) {
    _done = done ?? _done;
    _marks
      ..clear()
      ..add((_clock(), _done));
  }

  /// The transfer with [done] of [total] bytes moved; [last] when that is
  /// all of it, whatever size was expected.
  TransferProgress at(int done, int total, {bool last = false}) {
    _done = done;
    _total = total;
    final now = _clock();
    _marks.add((now, done));
    // Measured from the newest mark that is a whole window old, or from
    // the start until there is one.
    while (_marks.length > 2 && now - _marks[1].$1 >= window) {
      _marks.removeAt(0);
    }
    final (since, from) = _marks.first;
    final micros = (now - since).inMicroseconds;
    return TransferProgress(
      done,
      total,
      speed: micros > 0 && done > from ? (done - from) * 1e6 / micros : null,
      fraction: last ? 1 : null,
    );
  }
}

/// The least a piece carries, however slow the connection.
const smallestPiece = 64 << 10;

/// How much a piece should carry at [speed] bytes a second, at most
/// [most]: about half a second's worth. A connection sends one message at
/// a time, so everything else (what is typed, what Claude says) waits
/// behind a piece: on a slow connection a megabyte is seconds of that. A
/// fast one takes large pieces, and is not slowed by asking for each.
/// [unknown] is the size while no speed is known.
int pieceFor(double? speed, {required int most, required int unknown}) =>
    speed == null ? unknown : (speed / 2).round().clamp(smallestPiece, most);

/// Cuts [src] into pieces of [size] bytes (the last may be shorter, and an
/// empty stream gives one empty piece); of what [next] says, asked before
/// each piece, when that is given.
Stream<Uint8List> pieces(Stream<List<int>> src, int size, {int Function()? next}) async* {
  var buf = BytesBuilder(copy: false);
  var any = false;
  var cut = next?.call() ?? size;
  await for (final b in src) {
    buf.add(b);
    while (buf.length >= cut) {
      final all = buf.takeBytes();
      any = true;
      yield Uint8List.sublistView(all, 0, cut);
      buf = BytesBuilder(copy: false)..add(Uint8List.sublistView(all, cut));
      cut = next?.call() ?? size;
    }
  }
  if (buf.isNotEmpty || !any) yield buf.takeBytes();
}

/// Sends [src] one piece at a time through [send], which learns where each
/// piece starts and whether it is the last. Only one piece is read ahead.
/// [progress] learns how far it is after each piece, as [meter] measures.
Future<void> sendPieces(
  UploadSource src,
  Future<void> Function(Uint8List piece, int offset, bool last) send, [
  void Function(TransferProgress at)? progress,
  TransferMeter? meter,
]) async {
  final total = await src.length();
  meter ??= TransferMeter();
  meter.resumed(0);
  Uint8List? held;
  var off = 0;
  // Smaller pieces on a slow connection, never larger than the usual.
  double? speed;
  int size() => pieceFor(speed, most: transferPiece, unknown: transferPiece);
  await for (final piece in pieces(src.open(), transferPiece, next: size)) {
    if (held != null) {
      await send(held, off, false);
      off += held.length;
      final at = meter.at(off, total);
      speed = at.speed;
      progress?.call(at);
    }
    held = piece;
  }
  await send(held ?? Uint8List(0), off, true);
  progress?.call(meter.at(off + (held?.length ?? 0), total, last: true));
}

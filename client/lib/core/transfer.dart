// Sending files in pieces, so a large one never sits whole in memory.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// A file to send: read as a stream, so a large one never sits whole in
/// memory.
class UploadSource {
  UploadSource(this.name, this.length, this.open);

  UploadSource.bytes(this.name, Uint8List data) : length = (() async => data.length), open = (() => Stream.value(data));

  UploadSource.file(String path, {String? name})
    : name = name ?? path.split(Platform.pathSeparator).last,
      length = File(path).length,
      open = (() => File(path).openRead());

  final String name;
  final Future<int> Function() length;
  final Stream<List<int>> Function() open;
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

/// Cuts [src] into pieces of [size] bytes (the last may be shorter, and an
/// empty stream gives one empty piece).
Stream<Uint8List> pieces(Stream<List<int>> src, int size) async* {
  var buf = BytesBuilder(copy: false);
  var any = false;
  await for (final b in src) {
    buf.add(b);
    while (buf.length >= size) {
      final all = buf.takeBytes();
      any = true;
      yield Uint8List.sublistView(all, 0, size);
      buf = BytesBuilder(copy: false)..add(Uint8List.sublistView(all, size));
    }
  }
  if (buf.isNotEmpty || !any) yield buf.takeBytes();
}

/// Sends [src] one piece at a time through [send], which learns where each
/// piece starts and whether it is the last. Only one piece is read ahead.
Future<void> sendPieces(
  UploadSource src,
  Future<void> Function(Uint8List piece, int offset, bool last) send, [
  void Function(double done)? progress,
]) async {
  final total = await src.length();
  Uint8List? held;
  var off = 0;
  await for (final piece in pieces(src.open(), transferPiece)) {
    if (held != null) {
      await send(held, off, false);
      off += held.length;
      progress?.call(total <= 0 ? 0 : min(off / total, 1));
    }
    held = piece;
  }
  await send(held ?? Uint8List(0), off, true);
  progress?.call(1);
}

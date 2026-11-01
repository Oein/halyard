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

/// The most one piece of an upload or download carries.
const transferPiece = 4 << 20;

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

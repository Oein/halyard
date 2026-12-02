import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;

import 'transfer.dart';

const _maxBytes = 32 << 20;
const _maxPixels = 32 * 1000 * 1000;
const _headerBytes = 16;
const _imageExtensions = {'png', 'jpg', 'gif', 'bmp'};

/// Converts supported chat images before sending them. Existing WebP and
/// images that can't safely be decoded are sent as supplied.
Future<UploadSource> webpUploadSource(UploadSource source) async {
  final length = await source.length();
  if (length > _maxBytes) return source;
  final bytes = BytesBuilder(copy: false);
  var checkedHeader = false;
  await for (final chunk in source.open()) {
    if (bytes.length + chunk.length > _maxBytes) return source;
    bytes.add(chunk);
    if (!checkedHeader && bytes.length >= _headerBytes) {
      final header = bytes.takeBytes();
      final ext = _uploadImageType(header);
      if (!_imageExtensions.contains(ext)) return source;
      bytes.add(header);
      checkedHeader = true;
    }
  }
  if (!checkedHeader) return source;
  final encoded = await compute(_encodeWebp, bytes.takeBytes());
  if (encoded == null) return source;
  final name = source.name.replaceFirst(RegExp(r'\.(png|jpe?g|jpe|jfif|gif|bmp)$', caseSensitive: false), '');
  return UploadSource.bytes('${composeHangul(name)}.webp', encoded);
}

String? _uploadImageType(Uint8List bytes) =>
    bytes[0] == 0x42 && bytes[1] == 0x4d ? 'bmp' : sniffExtension(bytes);

Uint8List? _encodeWebp(Uint8List bytes) {
  try {
    final decoder = img.findDecoderForData(bytes);
    final info = decoder?.startDecode(bytes);
    if (info == null || info.width * info.height * info.numFrames > _maxPixels) return null;
    final image = decoder!.decode(bytes);
    if (image == null) return null;
    return img.encodeWebP(img.bakeOrientation(image), lossless: false, quality: 95);
  } catch (_) {
    return null;
  }
}

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Downloads [bytes] as [name], the way a link to a file does. Not
/// FilePicker.saveFile: it revokes the URL right after the click, before
/// some browsers have begun to read it, and refuses empty files and names
/// without an extension.
void browserDownload(String name, Uint8List bytes) {
  final blob = web.Blob([bytes.toJS].toJS, web.BlobPropertyBag(type: 'application/octet-stream'));
  final url = web.URL.createObjectURL(blob);
  final link = web.HTMLAnchorElement()
    ..href = url
    ..download = name
    ..style.display = 'none';
  web.document.body!.append(link);
  link.click();
  link.remove();
  // The browser reads the URL after the click, and does not tell when it is
  // done with it.
  Timer(const Duration(minutes: 1), () => web.URL.revokeObjectURL(url));
}

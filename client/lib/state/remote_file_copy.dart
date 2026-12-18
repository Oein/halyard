import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/transfer.dart';
import 'notices.dart';
import 'server_conn.dart';

const remoteFileLimit = 32 << 20;

Future<String> _digest(Uint8List bytes) async =>
    (await Sha256().hash(bytes)).bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

/// Watches the directory so editors that save by replacing the file work too.
class RemoteFileCopy {
  RemoteFileCopy(this.server, this.path, this.file, this.notices, this._base)
    : _observed = _base;

  static Future<RemoteFileCopy> watch(
    ServerConn server,
    String path,
    File file,
    NoticeStore notices,
    Uint8List original,
  ) async {
    final copy = RemoteFileCopy(
      server,
      path,
      file,
      notices,
      await _digest(original),
    );
    copy._watcher = file.parent.watch().listen(
      (_) => copy._schedule(),
      onError: (Object error) => notices.add(
        AppNotice('파일 사본의 변경을 감지할 수 없습니다.\n${file.path}\n$error', kind: NoticeKind.error),
      ),
    );
    notices.keep(copy.stop);
    copy._schedule();
    return copy;
  }

  static String _newUploadID() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  final _uploadID = _newUploadID();
  final ServerConn server;
  final String path;
  final File file;
  final NoticeStore notices;
  String _base;
  String _observed;
  Timer? _timer;
  StreamSubscription<FileSystemEvent>? _watcher;
  bool _stopped = false;

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    notices.forget(stop);
    await _watcher?.cancel();
  }

  bool _checking = false;
  bool _uploading = false;
  bool _pending = false;

  void _schedule() {
    if (_stopped) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 350), _check);
  }

  Future<Uint8List> _read() async {
    final handle = await file.open();
    try {
      final bytes = await handle.read(remoteFileLimit + 1);
      if (bytes.length > remoteFileLimit)
        throw StateError('파일이 너무 커서 업로드할 수 없습니다');
      return bytes;
    } finally {
      await handle.close();
    }
  }

  Future<void> _check() async {
    if (_checking || _uploading) {
      _pending = true;
      return;
    }
    _checking = true;
    try {
      final hash = await _digest(await _read());
      if (_stopped || hash == _observed) return;
      _observed = hash;
      if (hash == _base) {
        notices.remove(this);
        return;
      }
      notices.add(
        AppNotice(
          '원격 파일 사본이 수정되었습니다.\n${server.profile.label} · $path',
          actionLabel: '서버에 업로드',
          onUpload: _upload,
        ),
        key: this,
      );
    } on FileSystemException {
      // An atomic editor save can temporarily remove the old file.
    } on StateError catch (e) {
      if (!_stopped) notices.add(AppNotice('$e\n$path', kind: NoticeKind.error), key: this);
    } finally {
      _checking = false;
      if (_pending && !_uploading) {
        _pending = false;
        _schedule();
      }
    }
  }

  Future<void> _upload() async {
    if (_uploading) return;
    if (server.info?.checkedFileWrites != true) {
      throw StateError('안전하게 덮어쓰려면 서버의 Sailboat를 업데이트해 주세요.');
    }
    _uploading = true;
    try {
      final bytes = await _read();
      final hash = await _digest(bytes);
      if (hash == _base) return;
      await server.writeFile(
        path,
        UploadSource.bytes(file.uri.pathSegments.last, bytes),
        overwrite: true,
        expectedSha256: _base,
        uploadId: _uploadID,
      );
      _base = _observed = hash;
      notices.add(AppNotice('서버에 업로드했습니다.\n${server.profile.label} · $path'));
    } finally {
      _uploading = false;
      _schedule();
    }
  }
}

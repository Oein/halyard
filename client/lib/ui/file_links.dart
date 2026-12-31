import 'dart:io';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../platform/download_parts.dart';
import '../platform/downloads.dart';
import '../state/server_conn.dart';
import '../state/notices.dart';
import '../state/remote_file_copy.dart';
import 'attachments.dart';
import 'widgets.dart';
import '../platform/os.dart';

/// The path and optional source location carried by an agent's Markdown link.
class FileLink {
  const FileLink(this.path, this.line, this.column);

  final String path;
  final int? line;
  final int? column;

  static final _drive = RegExp(r'^[a-zA-Z]:[/\\]');
  static final _location = RegExp(r':([1-9][0-9]*)(?::([1-9][0-9]*))?$');
  static final _fragment = RegExp(
    r'^[Ll]([1-9][0-9]*)(?:[Cc]([1-9][0-9]*))?'
    r'(?:-[Ll]?[1-9][0-9]*(?:[Cc][1-9][0-9]*)?)?$',
  );

  static FileLink? parse(String href, String? cwd) {
    final fragmentStart = href.indexOf('#');
    final destination = fragmentStart == -1
        ? href
        : href.substring(0, fragmentStart);
    final windowsAbsolute = _drive.hasMatch(destination);
    final location = _location.firstMatch(destination);
    final target = location == null
        ? destination
        : destination.substring(0, location.start);
    final pathTarget = windowsAbsolute ? target.substring(2) : target;
    final anchor = fragmentStart == -1 ? '' : href.substring(fragmentStart);
    final uri = Uri.tryParse('$pathTarget$anchor');
    if (uri == null || uri.hasQuery) return null;
    if (uri.hasScheme && uri.scheme != 'file' && uri.scheme != 'sandbox') {
      return null;
    }
    if (uri.hasAuthority &&
        (uri.scheme != 'file' ||
            uri.host.isNotEmpty && uri.host != 'localhost')) {
      return null;
    }

    String path;
    try {
      path =
          (windowsAbsolute ? target.substring(0, 2) : '') +
          Uri.decodeComponent(uri.path);
    } on FormatException {
      return null;
    }
    if (uri.scheme == 'file' &&
        path.startsWith('/') &&
        _drive.hasMatch(path.substring(1))) {
      path = path.substring(1);
    }
    if (path.isEmpty || path.contains('\u0000')) return null;
    if (uri.scheme == 'sandbox' && !path.startsWith('/')) return null;
    final fragment = _fragment.firstMatch(uri.fragment);

    if (!path.startsWith('/') &&
        !path.startsWith('~/') &&
        !_drive.hasMatch(path)) {
      if (cwd == null || cwd.isEmpty) return null;
      final separator = _drive.hasMatch(cwd) ? '\\' : '/';
      path = cwd.endsWith('/') || cwd.endsWith('\\')
          ? '$cwd$path'
          : '$cwd$separator$path';
    }
    final position = fragment ?? location;
    return FileLink(
      path,
      int.tryParse(position?.group(1) ?? ''),
      int.tryParse(position?.group(2) ?? ''),
    );
  }

  String get name => path.split(RegExp(r'[/\\]')).last;
}

/// [session]: the session whose message has the link, which the file is
/// read for.
Future<void> openFileLink(
  BuildContext context,
  ServerConn conn,
  FileLink link, {
  String? session,
}) async {
  final notices = NoticeScope.maybeOf(context);
  final editor = AppScope.maybeOf(context)?.fileEditor ?? FileEditor.preview;
  final path = link.path;
  // A guest's copy could not be uploaded back.
  if (!isDesktop || editor == FileEditor.preview || conn.isGuest) {
    await showServerFilePreview(context, conn, path, link.name, session: session);
    return;
  }

  File? copy;
  RemoteFileCopy? watched;
  try {
    if (!conn.profile.local) {
      copy = await _downloadCopy(context, conn, path, link.name, session: session);
      if (!context.mounted) {
        await copy.parent.delete(recursive: true);
        return;
      }
    }
    final localPath = copy?.path ?? _localPath(conn, path);
    await _requireFile(localPath);
    final canWatch = copy != null && await copy.length() <= remoteFileLimit;
    if (copy != null && notices != null && canWatch) {
      try {
        watched = await RemoteFileCopy.watch(
          conn,
          path,
          copy,
          notices,
          await copy.readAsBytes(),
        );
      } catch (error) {
        notices.add(AppNotice('사본의 변경 감지를 시작할 수 없습니다.\n${copy.path}\n$error'));
      }
    }
    await _openEditor(editor, localPath, link.line, link.column);
    if (watched != null) {
      notices?.add(AppNotice('원격 파일을 사본으로 열었습니다. 수정 사항은 알림 센터에서 업로드할 수 있습니다.'));
    } else if (copy != null && !canWatch) {
      notices?.add(AppNotice('대용량 원격 파일을 로컬 사본으로 열었습니다.\n${copy.path}'));
    }
  } on ProcessException {
    await watched?.stop();
    if (copy != null) await copy.parent.delete(recursive: true);
    if (!context.mounted) return;
    showToast(context, '선택한 편집기를 실행할 수 없어 앱에서 엽니다.');
    await showServerFilePreview(context, conn, path, link.name, session: session);
  }
}

Future<void> showServerFilePreview(
  BuildContext context,
  ServerConn conn,
  String path,
  String name, {
  String? session,
}) => showAttachment(
  context,
  name,
  () => conn.readFile(
    path,
    maxBytes: previewLimitOf(conn),
    inspectHead: (head, size) => inspectPreviewHead(name, head, size),
    session: session,
  ),
  openOutside: (context) => openServerFileOutside(context, conn, path, name, session: session),
  download: (context) => saveServerFile(context, conn, path, name, session: session),
  shareFile: (context) => _downloadCopy(context, conn, path, name, session: session),
);

/// The largest file [conn]'s server lets the app preview; null: any.
int? previewLimitOf(ServerConn conn) => conn.info?.previewLimit ?? ServerInfo.defaultPreviewLimit;

/// Saves a complete server file, including files above the preview limit.
Future<void> saveServerFile(BuildContext context, ServerConn conn, String path, String name, {String? session}) async {
  final notices = NoticeScope.maybeOf(context);
  final got = await withProgressToast<Downloaded>(
    context,
    '$name 내려받는 중',
    (progress) => conn.download(path, progress: progress, session: session),
    backgroundDownload: name,
  );
  try {
    final file = got.file;
    if (file == null) {
      await savePreviewBytes(context.mounted ? context : null, name, got.bytes!, notices: notices);
      return;
    }
    final saved = await Downloads.saveFile(name, file);
    if (saved == null) {
      await Downloads.saveWithPicker(name, await got.read());
    } else {
      final message = '${Downloads.folderName}에 저장했습니다 · ${saved.name}';
      if (context.mounted) {
        showToast(context, message);
        await Downloads.shareSaved(saved.contentUri);
      } else {
        notices?.add(AppNotice(message, kind: NoticeKind.transfer));
      }
    }
  } finally {
    await got.discard();
  }
}

Future<void> openServerFileOutside(
  BuildContext context,
  ServerConn conn,
  String path,
  String name, {
  String? session,
}) async {
  final localPath = conn.profile.local
      ? _localPath(conn, path)
      : (await _downloadCopy(context, conn, path, name, session: session)).path;
  await _requireFile(localPath);
  await openExternal(localPath);
}

String _localPath(ServerConn conn, String path) {
  final home = conn.info?.home;
  return path.startsWith('~/') && home != null && home.isNotEmpty
      ? '$home${path.substring(1)}'
      : path;
}

Future<void> _requireFile(String path) async {
  if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
    throw StateError('파일을 찾을 수 없습니다');
  }
}

Future<File> _downloadCopy(
  BuildContext context,
  ServerConn conn,
  String path,
  String name, {
  String? session,
}) async {
  final downloaded = await withProgressToast<Downloaded>(
    context,
    '$name 내려받는 중',
    (progress) => conn.download(path, progress: progress, session: session),
    backgroundDownload: name,
  );
  try {
    final dir = await Directory.systemTemp.createTemp('halyard-file-');
    try {
      final safe = name
          .replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_')
          .replaceFirst(RegExp(r'[ .]+$'), '');
      final reserved =
          Os.isWindows &&
          RegExp(
            r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
            caseSensitive: false,
          ).hasMatch(safe);
      final basename = safe.isEmpty
          ? 'file'
          : reserved
          ? '_$safe'
          : safe;
      final file = File('${dir.path}${Os.pathSeparator}$basename');
      final source = downloaded.file;
      return source != null
          ? await source.copy(file.path)
          : await file.writeAsBytes(downloaded.bytes!);
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  } finally {
    await downloaded.discard();
  }
}

Future<void> _openEditor(
  FileEditor editor,
  String path,
  int? line,
  int? column,
) async {
  final code = editor == FileEditor.vscode;
  final name = code ? 'code' : 'cursor';
  final app = code ? 'Visual Studio Code' : 'Cursor';
  final candidates = [
    if (Os.isMacOS) ...[
      '/Applications/$app.app/Contents/Resources/app/bin/$name',
      if (Os.environment['HOME'] case final home?)
        '$home/Applications/$app.app/Contents/Resources/app/bin/$name',
    ],
    if (Os.isWindows)
      for (final key in ['LOCALAPPDATA', 'ProgramFiles'])
        if (Os.environment[key] case final base?)
          '$base${key == 'LOCALAPPDATA' ? r'\Programs' : ''}\\$app\\${code ? 'Code' : 'Cursor'}.exe',
  ];
  final executable =
      candidates
          .where((candidate) => File(candidate).existsSync())
          .firstOrNull ??
      (Os.isWindows ? '${code ? 'Code' : 'Cursor'}.exe' : name);
  final location = line == null
      ? path
      : '$path:$line${column == null ? '' : ':$column'}';
  final result = await Process.run(executable, [
    if (line != null) '--goto',
    location,
  ]);
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      const [],
      '${result.stderr}',
      result.exitCode,
    );
  }
}

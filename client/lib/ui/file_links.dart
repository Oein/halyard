import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/notices.dart';
import '../state/remote_file_copy.dart';
import 'attachments.dart';
import 'widgets.dart';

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

Future<void> openFileLink(
  BuildContext context,
  ServerConn conn,
  FileLink link,
) async {
  final notices = NoticeScope.maybeOf(context);
  final editor = AppScope.maybeOf(context)?.fileEditor ?? FileEditor.preview;
  final path = link.path;
  final load = () => conn.readFile(path, maxBytes: remoteFileLimit);
  if (!isDesktop || editor == FileEditor.preview) {
    await showAttachment(context, link.name, load);
    return;
  }

  final local = conn.profile.local;
  File? copy;
  Uint8List? original;
  RemoteFileCopy? watched;
  try {
    if (!local) {
      final data = await withProgressToast<Uint8List>(
        context,
        '${link.name} 내려받는 중',
        (progress) =>
            conn.readFile(path, maxBytes: remoteFileLimit, progress: progress),
      );
      if (!context.mounted) return;
      original = data;
      copy = await _downloadCopy(link.name, data);
    }
    final home = conn.info?.home;
    final localPath =
        copy?.path ??
        (path.startsWith('~/') && home != null && home.isNotEmpty
            ? '$home${path.substring(1)}'
            : path);
    if (await FileSystemEntity.type(localPath) != FileSystemEntityType.file) {
      throw StateError('파일을 찾을 수 없습니다');
    }
    if (copy != null && original != null && notices != null) {
      try {
        watched = await RemoteFileCopy.watch(
          conn,
          path,
          copy,
          notices,
          original,
        );
      } catch (error) {
        notices.add(AppNotice('사본의 변경 감지를 시작할 수 없습니다.\n${copy.path}\n$error'));
      }
    }
    await _openEditor(editor, localPath, link.line, link.column);
    if (watched != null) {
      notices?.add(AppNotice('원격 파일을 사본으로 열었습니다. 수정 사항은 알림 센터에서 업로드할 수 있습니다.'));
    }
  } on ProcessException {
    await watched?.stop();
    final downloaded = original;
    if (copy != null) await copy.parent.delete(recursive: true);
    if (!context.mounted) return;
    showToast(context, '선택한 편집기를 실행할 수 없어 앱에서 엽니다.');
    await showAttachment(
      context,
      link.name,
      downloaded == null ? load : () async => downloaded,
    );
  }
}

Future<File> _downloadCopy(String name, List<int> data) async {
  final dir = await Directory.systemTemp.createTemp('halyard-file-');
  try {
    final safe = name
        .replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_')
        .replaceFirst(RegExp(r'[ .]+$'), '');
    final reserved =
        Platform.isWindows &&
        RegExp(
          r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
          caseSensitive: false,
        ).hasMatch(safe);
    final basename = safe.isEmpty
        ? 'file'
        : reserved
        ? '_$safe'
        : safe;
    final file = File('${dir.path}${Platform.pathSeparator}$basename');
    await file.writeAsBytes(data);
    return file;
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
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
    if (Platform.isMacOS) ...[
      '/Applications/$app.app/Contents/Resources/app/bin/$name',
      if (Platform.environment['HOME'] case final home?)
        '$home/Applications/$app.app/Contents/Resources/app/bin/$name',
    ],
    if (Platform.isWindows)
      for (final key in ['LOCALAPPDATA', 'ProgramFiles'])
        if (Platform.environment[key] case final base?)
          '$base${key == 'LOCALAPPDATA' ? r'\Programs' : ''}\\$app\\${code ? 'Code' : 'Cursor'}.exe',
  ];
  final executable =
      candidates
          .where((candidate) => File(candidate).existsSync())
          .firstOrNull ??
      (Platform.isWindows ? '${code ? 'Code' : 'Cursor'}.exe' : name);
  final location = line == null
      ? path
      : '$path:$line${column == null ? '' : ':$column'}';
  final result = await Process.run(executable, [
    if (line != null) '--goto',
    location,
  ]);
  if (result.exitCode != 0)
    throw ProcessException(
      executable,
      const [],
      '${result.stderr}',
      result.exitCode,
    );
}

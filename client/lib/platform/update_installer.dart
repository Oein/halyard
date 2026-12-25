// Putting a downloaded release in place of the app that runs, and starting
// it again: macOS swaps the app bundle, Windows runs the installer (or
// copies over an unpacked zip) once the app has quit, Android hands the APK
// to the system's own installer.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'os.dart';

class UpdateException implements Exception {
  const UpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract final class UpdateInstaller {
  /// Whether this app can update itself. iOS and Linux have no build that
  /// it could install.
  static bool get supported => Os.isMacOS || Os.isWindows || Os.isAndroid;

  static String get _appDir => File(Platform.resolvedExecutable).parent.path;

  /// Windows: put there by the installer, rather than unpacked from the zip.
  static bool get _installed => File('$_appDir\\unins000.exe').existsSync();

  /// How the name of this platform's file in a release ends.
  static String get assetSuffix {
    if (Os.isMacOS) return '.dmg';
    if (Os.isWindows) return _installed ? '-Setup.exe' : '-windows-x64.zip';
    return '.apk';
  }

  /// Installs [file], which is release [version]. On a desktop the app quits
  /// and comes back as that version; on Android the system asks the user.
  static Future<void> install(File file, String version) async {
    if (Os.isAndroid) {
      await const MethodChannel('remote_cl/update').invokeMethod<void>('install', {'path': file.path});
      return;
    }
    if (Os.isMacOS) {
      final bundle = File(Platform.resolvedExecutable).parent.parent.parent;
      await swapMacBundle(dmg: file, bundle: bundle, version: version);
      await Process.start('/bin/sh', [
        '-c',
        macRelaunch,
        'halyard-update',
        '$pid',
        bundle.path,
        _oldBundle(bundle),
      ], mode: ProcessStartMode.detached);
    } else {
      await _startWindowsHelper(file);
    }
    await _quit();
  }

  static Future<void> _quit() async {
    // Should the window not close, the process ends all the same.
    Timer(const Duration(seconds: 3), () => exit(0));
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  }

  static String _oldBundle(Directory bundle) => '${bundle.parent.path}/.Halyard-old.app';

  /// Waits for the app ($1) to be gone, then opens the bundle ($2) again and
  /// drops the old one ($3).
  static const macRelaunch = r'''
i=0
while kill -0 "$1" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
/usr/bin/open "$2"
rm -rf "$3"
''';

  /// Puts the app in [dmg] where [bundle] is. The new one is copied beside
  /// it first, so that the swap is two renames and a failure before them
  /// leaves the app as it was.
  static Future<void> swapMacBundle({
    required File dmg,
    required Directory bundle,
    required String version,
    Future<ProcessResult> Function(String, List<String>) run = Process.run,
  }) async {
    // Opened straight from where it was downloaded, macOS runs a read-only
    // copy from a path of its own.
    if (!bundle.path.endsWith('.app') || bundle.path.contains('/AppTranslocation/')) {
      throw const UpdateException('Halyard를 응용 프로그램 폴더로 옮겨서 연 다음 업데이트하세요.');
    }
    Future<String> must(String command, List<String> args) async {
      final r = await run(command, args);
      if (r.exitCode != 0) throw UpdateException('업데이트를 설치하지 못했습니다: ${'${r.stderr}'.trim()}');
      return '${r.stdout}'.trim();
    }

    final staged = Directory('${bundle.parent.path}/.Halyard-new.app');
    final old = Directory(_oldBundle(bundle));
    final mount = await Directory.systemTemp.createTemp('halyard-update');
    try {
      if (staged.existsSync()) await staged.delete(recursive: true);
      if (old.existsSync()) await old.delete(recursive: true);
      await must('/usr/bin/hdiutil', [
        'attach', '-nobrowse', '-readonly', '-noautoopen', '-mountpoint', mount.path, dmg.path, //
      ]);
      try {
        await must('/usr/bin/ditto', ['${mount.path}/Halyard.app', staged.path]);
      } finally {
        await run('/usr/bin/hdiutil', ['detach', mount.path, '-force']);
      }
      // A release built under another version would offer itself forever.
      final got = await must('/usr/libexec/PlistBuddy', [
        '-c',
        'Print :CFBundleShortVersionString',
        '${staged.path}/Contents/Info.plist',
      ]);
      if (got != version) throw UpdateException('받은 앱의 버전이 $version이 아니라 $got입니다.');
      await bundle.rename(old.path);
      try {
        await staged.rename(bundle.path);
      } catch (_) {
        await old.rename(bundle.path);
        rethrow;
      }
    } on FileSystemException catch (e) {
      throw UpdateException('${bundle.parent.path} 폴더를 바꿀 수 없습니다: ${e.osError?.message ?? e.message}');
    } finally {
      try {
        if (staged.existsSync()) await staged.delete(recursive: true);
        await mount.delete();
      } catch (_) {}
    }
  }

  static Future<void> _startWindowsHelper(File file) async {
    final dir = file.parent.path;
    final env = {
      'HALYARD_PID': '$pid',
      'HALYARD_DIR': _appDir,
      'HALYARD_FILE': file.path,
      'HALYARD_STAGED': '$dir\\unpacked',
      'HALYARD_LOG': '$dir\\$logName',
    };
    const flags = ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass'];
    if (!_installed) {
      // Unpacked while the app still runs, so that it can say what is wrong.
      final r = await Process.run('powershell', [...flags, '-Command', windowsUnpack], environment: env);
      if (r.exitCode != 0) throw UpdateException('업데이트의 압축을 풀지 못했습니다: ${'${r.stderr}'.trim()}');
    }
    final script = File('$dir\\update.ps1');
    await script.writeAsString(windowsHelper);
    await Process.start(
      'powershell',
      [...flags, '-WindowStyle', 'Hidden', '-File', script.path],
      environment: env,
      // Not in the folder being replaced, which it would hold on to.
      workingDirectory: dir,
      mode: ProcessStartMode.detached,
    );
  }

  /// What the helper leaves beside the download: "ok", or what went wrong.
  static const logName = 'update.log';

  static const windowsUnpack = r'''
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (Test-Path -LiteralPath $env:HALYARD_STAGED) { Remove-Item -LiteralPath $env:HALYARD_STAGED -Recurse -Force }
Expand-Archive -LiteralPath $env:HALYARD_FILE -DestinationPath $env:HALYARD_STAGED
if (-not (Test-Path -LiteralPath (Join-Path $env:HALYARD_STAGED 'Halyard.exe'))) { throw 'Halyard.exe is missing' }
''';

  /// ASCII only: Windows PowerShell reads a script without a BOM in the
  /// system's code page. Paths come in the environment, in need of no
  /// quoting. The app is opened again whatever came of it, the old one if
  /// the user turned the installer's question down.
  static const windowsHelper = r'''
$ErrorActionPreference = 'Stop'
$dir = $env:HALYARD_DIR
$exe = Join-Path $dir 'Halyard.exe'
$sailboat = Join-Path $dir 'sailboat.exe'
try {
  $app = Get-Process -Id $env:HALYARD_PID -ErrorAction SilentlyContinue
  if ($app -and -not $app.WaitForExit(30000)) { $app.Kill(); $app.WaitForExit() }
  # The local server outlives the app and would keep its file from being replaced.
  Get-Process -Name sailboat -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $sailboat } | ForEach-Object {
    $_.Kill()
    $_.WaitForExit()
  }
  if (Test-Path -LiteralPath (Join-Path $dir 'unins000.exe')) {
    # Installed for this user or for all: the same again.
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{8C1F6A52-6E1B-4C55-9C0E-4D7B8F2A1E33}_is1'
    $scope = if (Test-Path -LiteralPath $key) { '/CURRENTUSER' } else { '/ALLUSERS' }
    $setup = Start-Process -FilePath $env:HALYARD_FILE -Wait -PassThru -ArgumentList @(
      '/SILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', $scope, "/DIR=`"$dir`"")
    if ($setup.ExitCode -ne 0) { throw "setup exited with $($setup.ExitCode)" }
  } else {
    robocopy $env:HALYARD_STAGED $dir /E /R:10 /W:1 /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy exited with $LASTEXITCODE" }
  }
  'ok' | Set-Content -Encoding UTF8 -LiteralPath $env:HALYARD_LOG
} catch {
  "$_" | Set-Content -Encoding UTF8 -LiteralPath $env:HALYARD_LOG
}
Start-Process -FilePath $exe -WorkingDirectory $dir
''';
}

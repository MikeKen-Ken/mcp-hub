import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../common/app_locale.dart';
import '../../common/resilient_file_ops.dart';
import '../../common/writable_temp.dart';
import '../../services/windows_detached_launcher.dart';
import '../../webdav/zip_directory_codec.dart';

/// 平台安装：Android 调起 APK 安装器；Windows 写 updater 并退出替换。
class AppUpdateInstaller {
  AppUpdateInstaller({MethodChannel? androidChannel})
    : _androidChannel =
          androidChannel ??
          const MethodChannel('com.mikeken.mcphub/app_update');

  final MethodChannel _androidChannel;

  bool get isSupported {
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isWindows;
  }

  static const int maxUpdateEntries = 5000;
  static const int maxUpdateTotalBytes = 512 * 1024 * 1024;

  /// 将 [zipFile] 解压到临时目录并返回有效载荷根目录。
  Future<Directory> extractZip(
    File zipFile, {
    @visibleForTesting int maxEntries = maxUpdateEntries,
    @visibleForTesting int maxTotalBytes = maxUpdateTotalBytes,
  }) async {
    final out = await WritableTemp.createDir('mcp_hub_update');
    try {
      await Isolate.run(
        () => _extractZipSafeSync(
          zipFile.path,
          out.path,
          maxEntries: maxEntries,
          maxTotalBytes: maxTotalBytes,
        ),
      );
      return resolveWindowsPayloadRoot(out);
    } catch (_) {
      try {
        if (await out.exists()) {
          await ResilientFileOps.deleteEntityResilient(
            out,
            delaysMs: ResilientFileOps.fastLockRetryDelaysMs,
          );
        }
      } catch (_) {}
      rethrow;
    }
  }

  /// 若 zip 多包了一层目录，定位含可执行文件的实际根目录。
  @visibleForTesting
  static Future<Directory> resolveWindowsPayloadRoot(
    Directory extracted, {
    String? exeFileName,
  }) async {
    final exeName =
        exeFileName ??
        (Platform.isWindows
            ? p.basename(Platform.resolvedExecutable)
            : 'mcp_hub.exe');
    final direct = File(p.join(extracted.path, exeName));
    if (await direct.exists()) return extracted;

    final children = await extracted.list().toList();
    final dirs = children.whereType<Directory>().toList();
    if (dirs.length == 1) {
      final nested = File(p.join(dirs.first.path, exeName));
      if (await nested.exists()) return dirs.first;
    }

    // 回退：任意一层子目录中找到同名 exe
    for (final dir in dirs) {
      final nested = File(p.join(dir.path, exeName));
      if (await nested.exists()) return dir;
    }
    return extracted;
  }

  static Future<String> digest(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  static Future<bool> matchesPayload(
    Directory source,
    Directory installed,
  ) async {
    await for (final item in source.list(recursive: true, followLinks: false)) {
      if (item is! File) continue;
      final name = p.relative(item.path, from: source.path);
      if (name.toLowerCase() == 'settings.json') continue;
      final dest = File(p.join(installed.path, name));
      if (!await dest.exists() ||
          await item.length() != await dest.length() ||
          await digest(item) != await digest(dest)) {
        return false;
      }
    }
    return true;
  }

  Future<bool> canRequestPackageInstalls() async {
    if (!Platform.isAndroid) return true;
    final result = await _androidChannel.invokeMethod<bool>(
      'canRequestPackageInstalls',
    );
    return result ?? false;
  }

  Future<void> openUnknownSourcesSettings() async {
    if (!Platform.isAndroid) return;
    await _androidChannel.invokeMethod<void>('openUnknownSourcesSettings');
  }

  Future<void> installAndroidApk(File apkFile) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError(
        tr(
          '仅 Android 支持安装 APK',
          'APK installation is supported only on Android',
        ),
      );
    }
    final allowed = await canRequestPackageInstalls();
    if (!allowed) {
      await openUnknownSourcesSettings();
      throw StateError(
        tr(
          '请先在系统设置中允许安装未知来源应用，然后再点击更新',
          'Allow installation from unknown sources, then click Update again',
        ),
      );
    }
    await _androidChannel.invokeMethod<void>('installApk', {
      'path': apkFile.path,
    });
  }

  /// 解析 Windows 上 PowerShell 的绝对路径，未找到时再回退 `'powershell.exe'`。
  @visibleForTesting
  static String resolveWindowsPowerShellPath({
    Map<String, String>? environment,
    bool Function(String path)? fileExistsSync,
  }) {
    final env = environment ?? Platform.environment;
    final systemRoot =
        env['SystemRoot'] ?? env['SYSTEMROOT'] ?? r'C:\Windows';
    final candidate = p.join(
      systemRoot,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
    final exists = fileExistsSync ?? ((path) => File(path).existsSync());
    return exists(candidate) ? candidate : 'powershell.exe';
  }

  /// 启动 PowerShell updater，等待本进程退出后覆盖安装目录并重启。
  Future<void> applyWindowsZipUpdate(
    Directory extractedDir, {
    DateTime? publishedAt,
    Future<void> Function()? onBeforeExit,
    @visibleForTesting void Function(int code)? exitProcess,
    @visibleForTesting
    Future<WindowsLaunchedProcess> Function(
      String executable,
      List<String> arguments,
    )?
    launchDetached,
    @visibleForTesting
    Duration launchGracePeriod = const Duration(milliseconds: 800),
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        tr(
          '仅 Windows 支持 ZIP 自更新',
          'ZIP self-update is supported only on Windows',
        ),
      );
    }
    final exePath = Platform.resolvedExecutable;
    final installDir = File(exePath).parent.path;
    final payloadDir = await resolveWindowsPayloadRoot(extractedDir);
    final scriptFile = await WritableTemp.createFile('mcp_hub_updater_', '.ps1');
    // UTF-8 BOM：降低 PS 5.1 误用系统 ANSI 码页的风险；脚本本身保持 ASCII。
    await ResilientFileOps.writeBytesAtomic(
      scriptFile,
      utf8.encode('\uFEFF$windowsUpdaterScript'),
    );

    if (onBeforeExit != null) {
      await onBeforeExit();
    }

    final powershellExe = resolveWindowsPowerShellPath();
    final args = <String>[
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      '-File',
      scriptFile.path,
      '-InstallDir',
      installDir,
      '-SourceDir',
      payloadDir.path,
      '-ExePath',
      exePath,
      '-TargetPid',
      '$pid',
      if (publishedAt != null) ...[
        '-PublishedAt',
        publishedAt.toUtc().toIso8601String(),
      ],
    ];

    // 通过 Win32 CreateProcessW (CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP)
    // 无窗口脱离拉起 powershell.exe，避开 Dart ProcessStartMode.detached 的
    // DETACHED_PROCESS（会导致 PowerShell 5.1 静默退出不执行脚本）及 cmd.exe 元字符解析。
    final launched = launchDetached != null
        ? await launchDetached(powershellExe, args)
        : WindowsDetachedLauncher.launchHidden(powershellExe, args);
    try {
      // 给 updater 一点启动时间，并确认它没有在等待本进程退出前就异常早退。
      await Future<void>.delayed(launchGracePeriod);
      final earlyExit = launched.exitCodeIfExited();
      if (earlyExit != null) {
        throw StateError(
          tr(
            '更新程序启动后异常退出（退出码 $earlyExit），未执行文件覆盖。请重试或手动下载安装包。',
            'Updater exited prematurely (exit code $earlyExit) before applying the update. Please retry or download manually.',
          ),
        );
      }
    } finally {
      launched.closeHandle();
    }
    (exitProcess ?? exit)(0);
  }
}

void _extractZipSafeSync(
  String zipPath,
  String outPath, {
  required int maxEntries,
  required int maxTotalBytes,
}) {
  if (FileSystemEntity.isLinkSync(outPath)) {
    throw FormatException('Linked destination: $outPath');
  }
  final outDir = Directory(outPath);
  if (!outDir.existsSync()) {
    outDir.createSync(recursive: true);
  }
  final canonicalOut = p.canonicalize(outPath);
  final input = InputFileStream(zipPath);
  try {
    final archive = decodeZipSafe(
      input,
      maxEntries: maxEntries,
      maxTotalBytes: maxTotalBytes,
      rejectSymlinks: true,
    );
    var files = 0;
    var totalBytes = 0;
    final createdDirs = <String>{};
    for (final entry in archive.files) {
      if (entry.isSymbolicLink || (entry.mode & 0xf000) == 0xa000) {
        throw FormatException(
          'Archive contains unsupported symlink entry: ${entry.name}',
        );
      }
      if (!entry.isFile) {
        final rawDir = entry.name.replaceAll('\\', '/');
        final trimmedDir = rawDir.endsWith('/')
            ? rawDir.substring(0, rawDir.length - 1)
            : rawDir;
        if (trimmedDir.isNotEmpty && safeZipRelativeSegments(trimmedDir) == null) {
          throw FormatException('Unsafe archive entry path: ${entry.name}');
        }
        continue;
      }
      final segments = safeZipRelativeSegments(entry.name);
      if (segments == null) {
        throw FormatException('Unsafe archive entry path: ${entry.name}');
      }
      final dest = File(p.joinAll([outPath, ...segments]));
      ResilientFileOps.assertNoSymlinkBetweenSync(
        rootDir: outPath,
        targetPath: dest.path,
      );
      if (!p.isWithin(canonicalOut, p.canonicalize(dest.path))) {
        throw FormatException(
          'Archive entry escapes destination: ${entry.name}',
        );
      }
      if (entry.size < 0 ||
          files + 1 > maxEntries ||
          totalBytes + entry.size > maxTotalBytes) {
        throw const FormatException('Archive exceeds extraction safety limits');
      }
      final remaining = maxTotalBytes - totalBytes;
      final content = readZipEntryBounded(entry, remaining);
      totalBytes += content.length;
      if (totalBytes > maxTotalBytes) {
        throw const FormatException('Archive exceeds extraction safety limits');
      }
      final parentPath = dest.parent.path;
      if (createdDirs.add(parentPath)) {
        dest.parent.createSync(recursive: true);
      }
      dest.writeAsBytesSync(content, flush: false);
      files += 1;
    }
  } finally {
    input.closeSync();
  }
}

/// Windows 自更新脚本（供单测在短路径 TEMP 下复现覆盖逻辑）。
///
/// **必须保持 ASCII**：Windows PowerShell 5.1 在 UTF-8（无/有 BOM）下解析含中文的
/// `.ps1` 可能直接 ParserError，导致不覆盖、不重启，且用户手动启动仍是旧版。
///
/// 安装目录 / 可执行文件路径均由调用方传入（当前进程的 exe 所在目录），
/// 不绑定固定盘符或用户目录。
@visibleForTesting
const windowsUpdaterScript = r'''
param(
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$SourceDir,
  [Parameter(Mandatory = $true)][string]$ExePath,
  [Parameter(Mandatory = $true)][int]$TargetPid,
  [string]$PublishedAt,
  [string]$StartupDir,
  [switch]$SkipLaunch
)
$ErrorActionPreference = 'Stop'
$log = Join-Path $env:TEMP ("mcp_hub_updater_" + $TargetPid + ".log")
function Write-Log([string]$msg) {
  $line = ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg)
  Add-Content -LiteralPath $log -Value $line -Encoding UTF8
}
function Get-CanonicalPath([string]$Path) {
  return (Get-Item -LiteralPath $Path).FullName.TrimEnd('\')
}
function Get-RelativePathFrom([string]$Root, [string]$FullPath) {
  $rootUri = New-Object System.Uri (($Root.TrimEnd('\') + '\'))
  $fileUri = New-Object System.Uri $FullPath
  if (-not $rootUri.IsBaseOf($fileUri)) {
    throw "File not under source dir: $FullPath"
  }
  return [Uri]::UnescapeDataString($rootUri.MakeRelativeUri($fileUri).ToString()).Replace('/', '\')
}
function Get-HubDigest([string]$Path) {
  $sha = [Security.Cryptography.SHA256]::Create()
  $file = [IO.File]::OpenRead($Path)
  try { return [BitConverter]::ToString($sha.ComputeHash($file)) }
  finally { $file.Dispose(); $sha.Dispose() }
}
function Invoke-ReplaceWithRetry([string]$Stage, [string]$Dest, [string]$Backup, [bool]$Exists) {
  $attempt = 0
  while ($true) {
    try {
      if ($Exists) {
        [IO.File]::Replace($Stage, $Dest, $Backup)
      } else {
        [IO.File]::Move($Stage, $Dest)
      }
      return
    } catch {
      $attempt++
      if ($attempt -ge 5) { throw }
      Start-Sleep -Milliseconds 200
    }
  }
}
$journal = New-Object System.Collections.ArrayList
$committed = $false
$preserve = $false
$stoppedTray = $false
$work = $null
try {
  Write-Log "Waiting for process exit PID=$TargetPid"
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    $proc = Get-Process -Id $TargetPid -ErrorAction SilentlyContinue
    if (-not $proc) { break }
    Start-Sleep -Milliseconds 400
  }
  if (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue) { throw "Hub is still running" }
  if (-not (Test-Path -LiteralPath $SourceDir)) {
    throw "Source dir missing: $SourceDir"
  }
  $InstallDir = Get-CanonicalPath $InstallDir
  $SourceDir = Get-CanonicalPath $SourceDir
  $ExePath = (Get-Item -LiteralPath $ExePath).FullName
  $installPrefix = $InstallDir.TrimEnd('\') + '\'
  Write-Log "InstallDir=$InstallDir"
  Write-Log "SourceDir=$SourceDir"
  Write-Log "ExePath=$ExePath"
  $trayNames = @('CodexTweaks.Windows.exe','codex-tweaks-backend.exe')
  $trayTargets = @()
  try {
    $trayTargets = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
      $_.ExecutablePath -and ($trayNames -contains $_.Name) -and $_.ExecutablePath.StartsWith($installPrefix,[StringComparison]::OrdinalIgnoreCase)
    })
  } catch {
    $trayTargets = @(Get-WmiObject Win32_Process -ErrorAction SilentlyContinue | Where-Object {
      $_.ExecutablePath -and ($trayNames -contains $_.Name) -and $_.ExecutablePath.StartsWith($installPrefix,[StringComparison]::OrdinalIgnoreCase)
    })
  }
  foreach ($tp in $trayTargets) {
    if ($tp.Name -ieq 'CodexTweaks.Windows.exe') { $stoppedTray = $true }
    Write-Log ("Stopping companion PID=" + $tp.ProcessId + " " + $tp.Name)
    Stop-Process -Id $tp.ProcessId -Force -ErrorAction SilentlyContinue
  }
  if ($trayTargets.Count -gt 0) {
    $trayDeadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $trayDeadline) {
      $alive = @($trayTargets | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
      if ($alive.Count -eq 0) { break }
      Start-Sleep -Milliseconds 300
    }
    $stillAlive = @($trayTargets | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
    if ($stillAlive.Count -gt 0) {
      Write-Log ("Warning: companion process still running after 10s: " + (($stillAlive | ForEach-Object { $_.ProcessId }) -join ','))
    }
  }
  foreach ($required in 'mcp_hub.exe','data\app.so') {
    if (!(Test-Path -LiteralPath (Join-Path $SourceDir $required) -PathType Leaf)) {
      throw "Missing payload: $required"
    }
  }
  $work = Join-Path $InstallDir ('.hub-update-' + [Guid]::NewGuid().ToString('N'))
  [IO.Directory]::CreateDirectory($work) | Out-Null
  $plan = New-Object System.Collections.ArrayList
  # Stage every changed file on the installation volume before committing any.
  Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force | ForEach-Object {
    $rel = Get-RelativePathFrom $SourceDir $_.FullName
    if ($rel -ieq 'settings.json') { return }
    $dest = Join-Path $InstallDir $rel
    $hash = Get-HubDigest $_.FullName
    $exists = [IO.File]::Exists($dest)
    if ($exists -and (Get-HubDigest $dest) -eq $hash) { return }
    $stage = Join-Path $work ($plan.Count.ToString() + '.new')
    [IO.File]::Copy($_.FullName, $stage)
    if ((Get-HubDigest $stage) -ne $hash) { throw "Staging failed: $rel" }
    [void]$plan.Add([pscustomobject]@{
      Dest=$dest; Stage=$stage; Backup=($stage + '.old'); Hash=$hash;
      Exists=$exists; Last=[int]($dest -ieq $ExePath)
    })
  }
  foreach ($item in ($plan | Sort-Object Last)) {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($item.Dest)) | Out-Null
    Invoke-ReplaceWithRetry $item.Stage $item.Dest $item.Backup $item.Exists
    [void]$journal.Add($item)
    if ((Get-HubDigest $item.Dest) -ne $item.Hash) { throw "Verify failed: $($item.Dest)" }
  }
  if ($PublishedAt) {
    [IO.File]::WriteAllText((Join-Path $InstallDir '.hub-installed-at'),$PublishedAt)
  }
  $committed = $true
  Write-Log "Verified $($journal.Count) replacements"
  try {
    $newTrayDirs = @(Get-ChildItem -LiteralPath $SourceDir -Directory -Filter 'CodexTray-*' -ErrorAction SilentlyContinue | Sort-Object -Descending -Property @{Expression={
      $v = $_.Name.Substring('CodexTray-'.Length)
      try { [version]($v.Split('+')[0].Split('-')[0]) } catch { [version]'0.0.0' }
    }}, @{Expression={
      $v = $_.Name.Substring('CodexTray-'.Length)
      [int](-not $v.Contains('-'))
    }}, @{Expression={$_.Name}})
    if ($newTrayDirs.Count -gt 0) {
      $newTrayExe = Join-Path (Join-Path $InstallDir $newTrayDirs[0].Name) 'CodexTweaks.Windows.exe'
      # Refresh Hub-managed shortcut before deleting old CodexTray-* dirs so 8.3 ShortPath matching works.
      $effectiveStartup = if ($StartupDir) { $StartupDir } else { [Environment]::GetFolderPath('Startup') }
      $shortcutPath = Join-Path $effectiveStartup 'Codex Tweaks (Hub).lnk'
      if ((Test-Path -LiteralPath $newTrayExe -PathType Leaf) -and (Test-Path -LiteralPath $shortcutPath -PathType Leaf)) {
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($shortcutPath)
        $oldTarget = $sc.TargetPath
        $isHubMeta = ($sc.Description -eq 'MCP Hub managed Codex tray') -and ($sc.Arguments -eq '--tray')
        $isHubShortcut = $false
        if ($isHubMeta -and $oldTarget) {
          if ($oldTarget.StartsWith($installPrefix,[StringComparison]::OrdinalIgnoreCase)) {
            $isHubShortcut = $oldTarget.Substring($installPrefix.Length) -match '^CodexTray(-\d+\.\d+\.\d+)?\\CodexTweaks\.Windows\.exe$'
          } elseif (Test-Path -LiteralPath $oldTarget -PathType Leaf) {
            try {
              $fso = New-Object -ComObject Scripting.FileSystemObject
              $shortOld = $fso.GetFile($oldTarget).ShortPath
              foreach ($candDir in (Get-ChildItem -LiteralPath $InstallDir -Directory -Filter 'CodexTray*' -ErrorAction SilentlyContinue)) {
                $candExe = Join-Path $candDir.FullName 'CodexTweaks.Windows.exe'
                if ((Test-Path -LiteralPath $candExe -PathType Leaf) -and ($fso.GetFile($candExe).ShortPath -ieq $shortOld)) {
                  $isHubShortcut = $true
                  break
                }
              }
            } catch {}
          }
        }
        if ($isHubShortcut) {
          $sc.TargetPath = $newTrayExe
          $sc.WorkingDirectory = Split-Path -Parent $newTrayExe
          $sc.Save()
          Write-Log ("Updated tray shortcut to " + $newTrayExe)
        }
      }
      $keepNames = @($newTrayDirs | ForEach-Object { $_.Name })
      Get-ChildItem -LiteralPath $InstallDir -Directory -Filter 'CodexTray-*' -ErrorAction SilentlyContinue | ForEach-Object {
        if ($keepNames -notcontains $_.Name) {
          Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
      if (-not $SkipLaunch -and $stoppedTray -and (Test-Path -LiteralPath $newTrayExe -PathType Leaf)) {
        Start-Process -FilePath $newTrayExe -ArgumentList '--tray' -WorkingDirectory (Split-Path -Parent $newTrayExe)
      }
    }
  } catch {
    Write-Log ("Warning: post-commit tray cleanup/shortcut update failed: " + $_.Exception.Message)
  }
  if (-not $SkipLaunch) {
    Write-Log "Launch $ExePath cwd=$InstallDir"
    Start-Process -FilePath $ExePath -WorkingDirectory $InstallDir
  } else {
    Write-Log "SkipLaunch"
  }
  Write-Log "Cleanup"
} catch {
  $failure = $_.Exception.Message
  if (!$committed) {
    for ($i=$journal.Count-1; $i -ge 0; $i--) {
      $item = $journal[$i]
      try {
        if ($item.Exists) {
          [IO.File]::Replace($item.Backup,$item.Dest,$item.Stage)
        } else {
          [IO.File]::Move($item.Dest,$item.Stage)
        }
      } catch {
        $failure += " Rollback failed: $($item.Dest). Backup: $work"
        $preserve = $true
      }
    }
    if (-not $SkipLaunch -and $stoppedTray -and -not $preserve) {
      try {
        $oldTrayDirs = @(Get-ChildItem -LiteralPath $InstallDir -Directory -Filter 'CodexTray-*' -ErrorAction SilentlyContinue | Sort-Object -Descending -Property @{Expression={
          $v = $_.Name.Substring('CodexTray-'.Length)
          try { [version]($v.Split('+')[0].Split('-')[0]) } catch { [version]'0.0.0' }
        }}, @{Expression={
          $v = $_.Name.Substring('CodexTray-'.Length)
          [int](-not $v.Contains('-'))
        }}, @{Expression={$_.Name}})
        if ($oldTrayDirs.Count -gt 0) {
          $oldTrayExe = Join-Path $oldTrayDirs[0].FullName 'CodexTweaks.Windows.exe'
          if (Test-Path -LiteralPath $oldTrayExe -PathType Leaf) {
            Start-Process -FilePath $oldTrayExe -ArgumentList '--tray' -WorkingDirectory $oldTrayDirs[0].FullName
          }
        }
      } catch {}
    }
  }
  Write-Log ("Update failed: " + $failure)
  if (!$SkipLaunch) {
    $shell = New-Object -ComObject WScript.Shell
    [void]$shell.Popup("Update failed. Close running copies and retry. See $log",0,"MCP Hub",16)
  }
  exit 1
} finally {
  if ($committed -and $SourceDir) {
    Remove-Item -LiteralPath $SourceDir -Recurse -Force -ErrorAction SilentlyContinue
  }
  if ($work -and !$preserve) {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
}
''';

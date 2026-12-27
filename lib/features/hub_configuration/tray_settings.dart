import 'package:package_info_plus/package_info_plus.dart';
import 'dart:io';
import 'dart:convert';
import 'package:path/path.dart' as p;

import '../../common/process_runner.dart';
import '../../common/resilient_file_ops.dart';

class TraySettings {
  static String? get local => Platform.environment['LOCALAPPDATA'];
  static Directory? get root => Platform.isWindows && local != null
      ? Directory(p.join(local!, 'Codex Tweaks'))
      : null;
  static File? get appearance => root == null
      ? null
      : File(p.join(root!.path, 'HubPreferences', 'ct-ken.json'));
  static Future<bool> installed() async {
    if (root == null) return false;
    try {
      final exe = p.join(
        Platform.environment['SystemRoot']!,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );
      final result = await ProcessRunner.runWithTimeout(
        exe,
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'''
$ErrorActionPreference='Stop'
Get-AppxPackage -Name OpenAI.Codex | ForEach-Object {
 if($_.Status -eq 'Ok' -and (Test-Path -LiteralPath (Join-Path $_.InstallLocation 'app\Codex.exe') -PathType Leaf)){'installed'}
}
''',
        ],
        timeout: const Duration(seconds: 15),
      );
      return result.exitCode == 0 && result.stdout.trim() == 'installed';
    } catch (_) {
      return false;
    }
  }

  // Only transport appearance settings and opaque project identifiers.
  static Map<String, dynamic> clean(Map raw) {
    final color = RegExp(r'^#[a-fA-F0-9]{6}$'),
        id = RegExp(r'^(loose|pin|k[a-z0-9]{1,12})$');
    final out = <String, dynamic>{};
    for (final k in [
      'tint',
      'motion',
      'hideMode',
      'startCodex',
      'chatLabel',
      'auto',
    ]) {
      if (raw[k] is bool) out[k] = raw[k];
    }
    for (final k in [
      'min',
      'other',
      'pins',
      'hours',
      'grace',
      'maxGroups',
      'pinDays',
    ]) {
      final value = raw[k];
      if (value is int && value > 0 && value <= 9999) out[k] = value;
    }
    for (final k in ['loose', 'recent', 'active']) {
      final value = raw[k];
      if (value is String && color.hasMatch(value)) out[k] = value;
    }
    final rawColors = raw['colors'];
    if (rawColors is Map) {
      out['colors'] = {
        for (final e in rawColors.entries)
          if (e.key is String &&
              id.hasMatch(e.key as String) &&
              e.value is String &&
              color.hasMatch(e.value as String))
            e.key as String: e.value as String,
      };
    }
    final rawOrder = raw['order'];
    if (rawOrder is List) {
      out['order'] = rawOrder
          .whereType<String>()
          .where(id.hasMatch)
          .take(500)
          .toList();
    }
    return out;
  }

  static Future<Map?> readAppearance() async {
    final file = appearance;
    if (file == null || !await file.exists()) return null;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) return null;
    return clean(decoded);
  }

  static Future<void> writeAppearance(Map value) async {
    final data = clean(value);
    if (data.isEmpty || appearance == null) return;
    final file = appearance!;
    await ResilientFileOps.writeStringAtomic(
      file,
      jsonEncode({
        ...data,
        'revision': DateTime.now().microsecondsSinceEpoch.toString(),
      }),
    );
  }

  // A trusted local companion ships next to Hub on Windows. No program path,
  // arguments, credentials or task XML are accepted from WebDAV.
  static Future<String> tray({bool? apply}) async {
    if (root == null) return 'unsupported';
    final bundled = p.join(
      p.dirname(Platform.resolvedExecutable),
      'CodexTray-${(await PackageInfo.fromPlatform()).version.split("+").first}',
      'CodexTweaks.Windows.exe',
    );
    final exe = p.join(
      Platform.environment['SystemRoot']!,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
    final result = await ProcessRunner.runWithTimeout(
      exe,
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'''
$ErrorActionPreference='Stop'
$t=Get-ScheduledTask -TaskName CodexTweaksAutoStart -ErrorAction SilentlyContinue
$dir=[Environment]::GetFolderPath('Startup')
$link=Join-Path $dir 'Codex Tweaks (Hub).lnk'
$marker='MCP Hub managed Codex tray'
function Test-HubShortcut($s){
  if($s.Description -ne $marker -or $s.Arguments -ne '--tray'){return $false}
  if($s.TargetPath -eq $env:HUB_LOCAL_TRAY){return $true}
  if(!(Test-Path -LiteralPath $env:HUB_LOCAL_TRAY -PathType Leaf) -or !(Test-Path -LiteralPath $s.TargetPath -PathType Leaf)){return $false}
  $f=New-Object -ComObject Scripting.FileSystemObject
  return $f.GetFile($s.TargetPath).ShortPath -eq $f.GetFile($env:HUB_LOCAL_TRAY).ShortPath
}
if($t){
  if($env:HUB_ENABLE_TRAY -ne 'disable' -and $t.State -ne 'Disabled' -and $t.Actions.Arguments -eq '--tray'){'tray'}else{'existing'}
}elseif(Test-Path -LiteralPath $link){
  $w=New-Object -ComObject WScript.Shell
 $s=$w.CreateShortcut($link)
 $parent=Split-Path -Parent $env:HUB_LOCAL_TRAY
 $root=Split-Path -Parent $parent
 $old=$s.TargetPath
 $owned=$s.Description -eq $marker -and $s.Arguments -eq '--tray' -and $old -and
   $old.StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase) -and
   $old.Substring($root.Length+1) -match '^CodexTray(-\d+\.\d+\.\d+)?\\CodexTweaks\.Windows\.exe$'
 if($owned -and $env:HUB_ENABLE_TRAY -eq 'yes' -and (Test-Path -LiteralPath $env:HUB_LOCAL_TRAY)){
   $s.TargetPath=$env:HUB_LOCAL_TRAY
   $s.WorkingDirectory=$parent
   $s.Save()
 }
 if(!$owned -and !(Test-HubShortcut $s)){'existing'}
 elseif($env:HUB_ENABLE_TRAY -eq 'disable'){Remove-Item -LiteralPath $link; 'removed'}
  else{'tray'}
}
elseif($env:HUB_ENABLE_TRAY -ne 'yes'){'off'}
elseif(!(Test-Path -LiteralPath $env:HUB_LOCAL_TRAY -PathType Leaf)){'missing'}
elseif(Get-ChildItem -LiteralPath $dir -Filter '*Codex*Tweaks*.lnk'){'existing'}
else{
  $w=New-Object -ComObject WScript.Shell
  $s=$w.CreateShortcut($link)
  $s.TargetPath=$env:HUB_LOCAL_TRAY
  $s.WorkingDirectory=Split-Path -Parent $env:HUB_LOCAL_TRAY
  $s.Arguments='--tray'
  $s.Description=$marker
  $s.Save()
  if(!(Test-HubShortcut ($w.CreateShortcut($link)))){throw 'shortcut failed'}
  'created'
}
''',
      ],
      environment: {
        'HUB_LOCAL_TRAY': bundled,
        'HUB_ENABLE_TRAY': apply == null
            ? 'no'
            : apply
            ? 'yes'
            : 'disable',
      },
      timeout: const Duration(seconds: 20),
    );
    if (result.exitCode != 0) {
      throw StateError('Startup configuration unavailable');
    }
    return result.stdout.trim();
  }
}

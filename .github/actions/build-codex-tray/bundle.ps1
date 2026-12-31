[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Release
)
$ErrorActionPreference = 'Stop'
$publish = Join-Path $Source 'artifacts/windows/win-x64/publish'
# Older updaters copy in place. Never overwrite the running legacy tray.
$version = (Get-Item (Join-Path $Release 'mcp_hub.exe')).VersionInfo.ProductVersion.Split('+')[0]
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid Hub version' }
if (Test-Path (Join-Path $Release 'CodexTray')) { throw 'Legacy tray in build' }
$target = Join-Path $Release "CodexTray-$version"
if (!(Test-Path -LiteralPath (Join-Path $Release 'mcp_hub.exe') -PathType Leaf)) {
    throw 'Missing Hub executable'
}
if (Test-Path -LiteralPath $target) { throw 'Expected a clean Hub build' }
foreach ($name in 'CodexTweaks.Windows.exe','CodexTweaks.Windows.dll','CodexTweaks.Windows.pri','codex-tweaks-backend.exe') {
    if ((Get-Item -LiteralPath (Join-Path $publish $name)).Length -eq 0) { throw "Empty $name" }
}
$packages = Get-ChildItem -LiteralPath (Join-Path $publish 'Tweaks/packages') -Force
if (@($packages).Count -ne 1 -or $packages.Name -ne 'codex-tweaks-sample') {
    throw 'Only the upstream sample package may ship'
}
$forbidden = Get-ChildItem -LiteralPath $publish -Recurse -Force | Where-Object {
    $_.Name -match '^(ct-ken|HubPreferences|\.env.*|auth\.json|accounts\.json|credentials.*|.*\.log|.*\.db|.*\.sqlite|catalog\.json|webdav.*\.json)$'
}
if ($forbidden) { throw 'Unexpected local data in tray build' }
# The upstream and customized packages share an app version. Verify the
# embedded assembly build number and permission UI before shipping either.
$assembly = Join-Path $publish 'CodexTweaks.Windows.dll'
$ui = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($assembly))
$build = [regex]::Match($ui, 'CodexTweaksBuildNumber[\x01-\x0a](\d+)\x00\x00')
if (!$build.Success -or $build.Groups[1].Value -ne '2') { throw 'Expected custom tray build 2' }
$server = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $publish 'codex-tweaks-backend.exe')))
$ui = $ui.Replace([string][char]0, '')
if (!$ui.Contains('--tray')) { throw 'Missing tray startup mode' }
foreach ($binary in $ui,$server) {
    if ($binary.Contains('packages.nodeAuthorizationReason') -or
        !$binary.Contains('packages.nodeAuthorizationWarning') -or
        !$binary.Contains('packages.nodeAuthorizationAllow')) {
        throw 'Unexpected Node authorization UI. Check the pinned tray patch.'
    }
}
Copy-Item -LiteralPath $publish -Destination $target -Recurse
Copy-Item -LiteralPath (Join-Path $Source 'LICENSE') -Destination (Join-Path $target 'LICENSE.txt')
Write-Host 'Validated CodexTray (win-x64)'

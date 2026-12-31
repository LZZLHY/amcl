# 独立电脑直装入口。只改变 desktop 本次签名，结束后由原包装器恢复本机配置。
[CmdletBinding()]
param(
    [string]$DeveloperIdDir = $env:AMCL_DEVELOPER_ID_DIR,
    [string]$ReleaseProfile = $env:AMCL_RELEASE_PROFILE,
    [string]$InstallerSdk = $env:AMCL_INSTALLER_SDK,
    [string]$OutputDirectory = $env:AMCL_INSTALLER_OUT,
    [switch]$Release,
    [switch]$CheckOnly,
    [switch]$DeepAudit
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
# 独立进程只传本次配置；不得把私钥、口令或开发者登录凭据写入构建输出。
$keys = @('AMCL_DEVELOPER_ID_DIR','AMCL_RELEASE_PROFILE','AMCL_INSTALLER_SDK','AMCL_INSTALLER_OUT')
$before = @{}
foreach ($key in $keys) { $before[$key] = [Environment]::GetEnvironmentVariable($key,'Process') }
try {
    if (!$DeveloperIdDir) { throw '请通过 -DeveloperIdDir 或 AMCL_DEVELOPER_ID_DIR 指向独立证书目录。' }
    $env:AMCL_DEVELOPER_ID_DIR = (Resolve-Path -LiteralPath $DeveloperIdDir).Path
    if ($ReleaseProfile) { $env:AMCL_RELEASE_PROFILE = (Resolve-Path -LiteralPath $ReleaseProfile).Path }
    if ($InstallerSdk) { $env:AMCL_INSTALLER_SDK = (Resolve-Path -LiteralPath $InstallerSdk).Path }
    if ($OutputDirectory) { $env:AMCL_INSTALLER_OUT = [IO.Path]::GetFullPath($OutputDirectory) }
    $invokeArgs = @('-NoProfile','-File',(Join-Path $root 'scripts/invoke-build-menu.ps1'),
        '-Product','desktop','-Certificate','developerId','-BuildMode','release','-ValidationProfile','full')
    if ($Release) { $invokeArgs += '-Release' }
    if ($DeepAudit) { $invokeArgs += '-DeepAudit' }
    if ($CheckOnly) { $invokeArgs += '-CheckOnly' }
    $profilePath = Join-Path $root 'build-profile.json5'
    $beforeHash = (Get-FileHash -LiteralPath $profilePath).Hash
    & $pwsh @invokeArgs
    $code = $LASTEXITCODE
    if ((Get-FileHash -LiteralPath $profilePath).Hash -ne $beforeHash) { throw '原签名配置未恢复，停止封装。' }
    if ($code -ne 0) { throw '电脑签名配置或完整 HAP 构建未通过。' }
    if (!$CheckOnly) {
        $packArgs = @((Join-Path $root 'scripts/package-desktop-installer.mjs'))
        if ($Release) { $packArgs += '--release' }
        & node @packArgs
        if ($LASTEXITCODE -ne 0) { throw '电脑直装包封装或验签失败。' }
    }
} finally {
    foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key,$before[$key],'Process') }
}

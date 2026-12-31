[CmdletBinding()]
param(
    [ValidateSet('debug','release','developerId')][string]$Certificate = 'debug',
    [ValidateSet('default','desktop','store','sideload')][string]$Product = 'default',
    [ValidateSet('debug','release')][string]$BuildMode = 'debug',
    [string]$ProjectRoot = '',
    [switch]$CheckOnly,
    [ValidateSet('full','quick')][string]$ValidationProfile = 'full',
    [switch]$Fresh,
    # 正式发行候选必须显式开启源码/远端/洁净门；仅选择 release 编译模式不隐式授予发行资格。
    [switch]$Release,
    # 仅显式 full 才能追加重型输入闭包双扫；正常 quick 由主入口拒绝此组合。
    [switch]$DeepAudit
)
$ErrorActionPreference = 'Stop'
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
if (!$ProjectRoot) { $ProjectRoot = Split-Path -Parent $PSScriptRoot }
$ProjectRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
$helper = Join-Path $PSScriptRoot 'build-menu-signing.mjs'
$profile = Join-Path $ProjectRoot 'build-profile.json5'
$builder = Join-Path $ProjectRoot 'build-hap.ps1'
$backup = Join-Path $ProjectRoot '.secrets\amcl-build-menu-profile.backup'
$backedUp = $false
$exitCode = 1

try {
    # Developer ID 仅用于经过完整审核的电脑 release 目标，绝不借给调试或通用产品。
    if ($Certificate -eq 'developerId' -and ($Product -ne 'desktop' -or $BuildMode -ne 'release' -or $ValidationProfile -ne 'full')) {
        throw 'Developer ID 仅适用于 desktop/release/full。'
    }
    if (!(Test-Path -LiteralPath $builder -PathType Leaf)) { throw "找不到权威构建脚本：$builder" }
    $node = @(Get-Command node.exe -ErrorAction Stop)[0].Source
    $selectionText = & $node $helper inspect --root $ProjectRoot --kind $Certificate --product $Product
    if ($LASTEXITCODE -ne 0) { throw '签名材料检查失败，请查看上方具体文件路径。' }
    $selection = $selectionText | ConvertFrom-Json
    Write-Host "签名证书：$($selection.certpath)"
    Write-Host "证书库  ：$($selection.storeFile)"
    Write-Host "授权文件：$($selection.profile)"
    if ($CheckOnly) { exit 0 }

    $secrets = @{}
    $prepareArgs = @($helper, 'prepare', '--root', $ProjectRoot, '--kind', $Certificate, '--product', $Product)
    if ($selection.needsPasswords) {
        throw '已找到 Release 证书，但没有已保存的加密签名配置。请在 DevEco 导入一次签名配置，或设置 AMCL_RELEASE_PROFILE；菜单不再重复询问密码。'
    }

    # Backup bytes exactly and refuse to overwrite recovery data from an
    # interrupted or concurrent menu. Nothing changes before final confirmation.
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $backup)) | Out-Null
    $savedBytes = [System.IO.File]::ReadAllBytes($profile)
    $stream = [System.IO.File]::Open($backup, [System.IO.FileMode]::CreateNew)
    try { $stream.Write($savedBytes, 0, $savedBytes.Length) } finally { $stream.Dispose() }
    $backedUp = $true
    $payload = ConvertTo-Json -InputObject $secrets -Compress
    $payload | & $node @prepareArgs
    if ($LASTEXITCODE -ne 0) { throw '签名配置准备失败；未开始编译。' }
    $secrets.Clear(); $payload = $null

    $shell = (Get-Process -Id $PID).Path
    Push-Location -LiteralPath $ProjectRoot
    try {
        # 签名包装器只透传验证档，完整门禁仍由唯一 HAP 入口决定；原字节恢复覆盖两档失败。
        $buildArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $builder,
            '-Product', $Product, '-BuildMode', $BuildMode, '-HapKind', 'signed', '-ValidationProfile', $ValidationProfile)
        if ($Fresh) { $buildArguments += '-Fresh' }
        if ($Release) { $buildArguments += '-Release' }
        if ($DeepAudit) { $buildArguments += '-DeepAudit' }
        & $shell @buildArguments
        $exitCode = $LASTEXITCODE
    } finally { Pop-Location }
} catch {
    Write-Host "[构建菜单] $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
} finally {
    if ($secrets) { $secrets.Clear() }
    $payload = $null
    if ($backedUp) {
        try {
            [System.IO.File]::WriteAllBytes($profile, [System.IO.File]::ReadAllBytes($backup))
            Remove-Item -LiteralPath $backup -ErrorAction Stop
        } catch {
            Write-Host "[构建菜单] 原签名配置恢复失败，备份保留在：$backup" -ForegroundColor Red
            $exitCode = 1
        }
    }
}
exit $exitCode

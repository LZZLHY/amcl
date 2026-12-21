param(
    [string]$SourceRepo = "",
    [string]$BuildRoot = "",
    [switch]$Deploy,
    [switch]$Candidate,
    [switch]$Controller,
    [string]$MainCandidateReceipt = '',
    [string]$RecipeCommit = ''
)

# 候选不具备工程消费/锁定交付资格。必须在路径解析、helper、目录或工具调用前拒绝，
# 不能先运行部分构建或部署，再用最终标签解释成“只是候选”。
if ($Candidate -and $Deploy) { throw 'Candidate cannot be combined with Deploy; candidate artifacts must remain outside project libs' }
if ($RecipeCommit -and (-not $Candidate -or $RecipeCommit -cnotmatch '^[0-9a-f]{40}$')) {
    throw 'RecipeCommit requires Candidate and an exact lowercase 40-character AMCL commit'
}
if ($Candidate -and $Controller -and -not $MainCandidateReceipt) {
    throw 'Controller candidate requires -MainCandidateReceipt from the paired window candidate'
}
$InvocationStartedAt = (Get-Date).ToString('o')

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot = [System.IO.Path]::GetFullPath((Join-Path $ScriptDir '..'))
$LockPath = Join-Path $ProjectRoot 'deps.lock'
# SDL 的锁定输入仍在工程中；打补丁的工作树和编译结果必须留在工作区统一构建目录。
# helper 根据当前 checkout 生成隔离路径，避免不同工作树共享同一 CMake 缓存。
. (Join-Path $ScriptDir 'lib\workspace-paths.ps1')
$AllowedOutputRoot = Get-AmclWorkspacePath -Kind build -Id 'sdl3' -ProjectRoot $ProjectRoot
$CandidateReceipt = $null
$CandidateReceiptPath = ''
$OutputReserved = $false
$Phase = 'initialization'

function File-Identity([string]$Path) {
    # 只公布路径、大小和摘要，不把工具/输入正文复制进普通日志。缺失对象由调用方明确拒绝。
    $Item = Get-Item -LiteralPath $Path
    if ($Item.PSIsContainer) { throw "Expected file: $Path" }
    return [ordered]@{ path = $Item.FullName; size = $Item.Length; sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
}

function Text-Sha256([string]$Text) {
    # ordered输入清单的独立摘要固定UTF-8字节；不依赖PowerShell默认编码或绝对仓库位置。
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($Hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $Hasher.Dispose() }
}

function Write-CandidateReceipt {
    if (-not $Candidate -or $null -eq $CandidateReceipt -or [string]::IsNullOrWhiteSpace($CandidateReceiptPath)) { return }
    [System.IO.File]::WriteAllText($CandidateReceiptPath, ($CandidateReceipt | ConvertTo-Json -Depth 15) + "`n", [Text.UTF8Encoding]::new($false))
}

function Confirm-FrozenRecipe([string[]]$Inputs) {
    # 比对工作树实际文件和冻结提交的 blob，不能仅凭 HEAD、文件名或锁中旧摘要签发来源。
    $Head = (Invoke-Checked 'git' @('rev-parse', '--verify', 'HEAD') -Capture).Trim()
    if ($Head -cne $RecipeCommit) { throw "SDL recipe commit differs from checkout HEAD: $Head" }
    $Blobs = @{}
    foreach ($Entry in (Invoke-Checked 'git' (@('ls-tree', '-r', '--full-tree', $RecipeCommit, '--') + $Inputs) -Capture)) {
        if ($Entry -cnotmatch '^100(?:644|755) blob ([0-9a-f]{40})\t(.+)$') { throw "Invalid frozen SDL recipe entry: $Entry" }
        $Blobs[$Matches[2]] = $Matches[1]
    }
    # 用 Git 的检出换行规则比脚本和宿主头，SDL patch 已由 .gitattributes 固定为原始字节。
    $Actual = @(Invoke-Checked 'git' (@('hash-object', '--') + $Inputs) -Capture)
    if ($Blobs.Count -ne $Inputs.Count -or $Actual.Count -ne $Inputs.Count) { throw 'SDL recipe inputs missing from frozen commit' }
    for ($i = 0; $i -lt $Inputs.Count; $i++) {
        if ($Blobs[$Inputs[$i]] -cne $Actual[$i]) { throw "SDL recipe input differs from frozen commit: $($Inputs[$i])" }
    }
}

function Resolve-BuildOutput {
    # 仅接受helper核验过的仓外统一build根下fresh路径，不覆盖旧构建/收据，也不写工程libs。
    if ([string]::IsNullOrWhiteSpace($script:BuildRoot)) {
        $script:BuildRoot = Join-Path $AllowedOutputRoot ("run-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    }
    $script:BuildRoot = Get-AmclWorkspacePath -Kind build -Id 'sdl3' -ProjectRoot $ProjectRoot -ExplicitPath $script:BuildRoot
    $AllowedPrefix = $AllowedOutputRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $script:BuildRoot.StartsWith($AllowedPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw "BuildRoot must stay under $AllowedOutputRoot" }
    if (Test-Path -LiteralPath $script:BuildRoot) { throw "BuildRoot already exists; choose a fresh path: $script:BuildRoot" }
}

function Resolve-NativeSdk {
    # SDK仍来自显式环境/现有local.properties，不切换用户SDK或伪造编译器身份。
    $SdkRoots = @()
    if (-not [string]::IsNullOrWhiteSpace($env:DEVECO_SDK_HOME)) { $SdkRoots += $env:DEVECO_SDK_HOME }
    $LocalProperties = Join-Path $ProjectRoot 'local.properties'
    if (Test-Path -LiteralPath $LocalProperties) {
        $SdkLine = Get-Content -LiteralPath $LocalProperties | Where-Object { $_ -match '^hwsdk\.dir=' } | Select-Object -First 1
        if ($SdkLine) { $SdkRoots += (($SdkLine -replace '^hwsdk\.dir=', '') -replace '\\\\', '\') }
    }
    $SdkCandidates = foreach ($SdkRoot in $SdkRoots) {
        $FullSdkRoot = [IO.Path]::GetFullPath($SdkRoot)
        $FullSdkRoot
        Join-Path $FullSdkRoot 'default\openharmony'
    }
    $Resolved = $SdkCandidates | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'native\llvm\bin\clang.exe') } | Select-Object -First 1
    if (-not $Resolved) { throw 'HarmonyOS native SDK not found; set DEVECO_SDK_HOME or hwsdk.dir in local.properties' }
    return $Resolved
}

function Read-LockField([string]$Section, [string]$Key) {
    $inside = $false
    foreach ($raw in Get-Content -LiteralPath $LockPath) {
        $line = $raw.TrimEnd("`r")
        if ($line -match '^\s*\[(.+)\]\s*$') {
            $inside = $Matches[1] -eq $Section
            continue
        }
        if (-not $inside) { continue }
        $match = [regex]::Match($line, '^\s*' + [regex]::Escape($Key) + '\s*=\s*([^#]*?)\s*(?:#.*)?$')
        if ($match.Success) { return $match.Groups[1].Value.Trim() }
    }
    throw "deps.lock [$Section].$Key is missing"
}

function Invoke-Checked([string]$File, [string[]]$Arguments, [string]$WorkingDirectory = $ProjectRoot, [switch]$Capture) {
    # 候选每条命令记录实际可执行文件和参数、目录、实取起止与返回码；工具异常也保留失败。
    $Entry = $null
    $Executable = $File
    if ($Candidate) {
        $Executable = (Get-Command $File -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        $Entry = [ordered]@{ phase = $script:Phase; tool = (File-Identity $Executable); arguments = @($Arguments); workingDirectory = $WorkingDirectory; startedAt = (Get-Date).ToString('o'); finishedAt = $null; exitCode = $null }
        $script:CandidateReceipt.commands += $Entry
    }
    Push-Location $WorkingDirectory
    try {
        if ($Capture) { $Captured = @(& $Executable @Arguments) }
        else { & $Executable @Arguments }
        $ExitCode = $LASTEXITCODE
        if ($null -ne $Entry) { $Entry.exitCode = $ExitCode }
        if ($ExitCode -ne 0) { throw "command failed ($ExitCode): $Executable $($Arguments -join ' ')" }
        if ($Capture) { return $Captured }
    } finally {
        Pop-Location
        if ($null -ne $Entry) { $Entry.finishedAt = (Get-Date).ToString('o') }
        Write-CandidateReceipt
    }
}

try {
if ($Candidate) {
    # 候选先预约自己的fresh目录，便于即使pin/SDK/源码准备失败也保留明确Failed收据。
    # 不合法或已有BuildRoot在创建前拒绝，因此没有覆盖其它任务收据的兜底写路径。
    Resolve-BuildOutput
    New-Item -ItemType Directory -Path $BuildRoot | Out-Null
    $OutputReserved = $true
    $CandidateReceiptPath = Join-Path $BuildRoot 'candidate-receipt.json'
    $CandidateReceipt = [ordered]@{
        schemaVersion = 1; mode = 'candidate'; state = 'Running'; lockedArtifactApproved = $false
        startedAt = $InvocationStartedAt; finishedAt = $null; timezone = 'Asia/Shanghai'
        script = (File-Identity $MyInvocation.MyCommand.Path)
        invocation = [ordered]@{ sourceRepo = $SourceRepo; buildRoot = $BuildRoot; candidate = $true; deploy = $false }
        source = $null; patchset = $null; sdk = $null; artifact = $null; lockedExpected = $null
        commands = @(); error = $null
    }
    Write-CandidateReceipt
}

$Phase = 'locked-source-inputs'
# 主库与独立手柄库使用同一上游及工具链，各自校验实际 ELF 及追加补丁的完整身份。
$ArtifactSection = if ($Controller) { 'sdl3-controller' } else { 'sdl3-native' }
$LibraryName = if ($Controller) { 'libamcl_sdl_controller.so' } else { 'libSDL3.so' }
$DigestArguments = @('--json')
if ($Controller) { $DigestArguments += '--controller' }
$Commit = Read-LockField 'sdl3-native' 'commit'
$AbiBase = Read-LockField 'sdl3-native' 'abi_base'
$Revision = Read-LockField $ArtifactSection 'version_string'
$ExpectedPatchsetSha = (Read-LockField $ArtifactSection 'patchset_sha256').ToLowerInvariant()
$ExpectedSize = [long](Read-LockField $ArtifactSection 'size')
$ExpectedSha = (Read-LockField $ArtifactSection 'sha256').ToLowerInvariant()
$ExpectedHapSize = [long](Read-LockField $ArtifactSection 'hap_size')
$ExpectedHapSha = (Read-LockField $ArtifactSection 'hap_sha256').ToLowerInvariant()

if ($Commit -notmatch '^[0-9a-f]{40}$' -or $AbiBase -notmatch '^[0-9a-f]{40}$') {
    throw 'SDL3 commit/abi_base must be exact 40-character hashes'
}
if ($Revision -notlike "SDL-$($Commit.Substring(0, 8))-amcl-*" -or (Read-LockField $ArtifactSection 'commit') -ne $Commit) {
    throw "version_string does not contain pinned commit prefix: $Revision"
}
if ($ExpectedPatchsetSha -notmatch '^[0-9a-f]{64}$') {
    throw 'SDL3 patchset_sha256 must be exact lowercase 64-character hex'
}
$DigestScript = Join-Path $ProjectRoot 'scripts\sdl3-patchset-digest.mjs'
$Phase = 'ordered-patch-inputs'
$PatchsetReport = ((Invoke-Checked 'node' (@($DigestScript) + $DigestArguments) -Capture) -join "`n") | ConvertFrom-Json
$ActualPatchsetSha = ([string]$PatchsetReport.sha256).ToLowerInvariant()
if ($ActualPatchsetSha -notmatch '^[0-9a-f]{64}$') { throw 'SDL3 actual patchset digest is invalid' }
if (-not $Candidate -and $ActualPatchsetSha -ne $ExpectedPatchsetSha) {
    throw "SDL3 patchset mismatch: actual=$ActualPatchsetSha expected=$ExpectedPatchsetSha"
}
$SeriesName = if ($Controller) { 'series-controller' } else { 'series' }
$Series = Join-Path $ProjectRoot ('prebuilt\sdl3\upstream\' + $SeriesName)
if ($RecipeCommit) {
    $Phase = 'frozen-recipe-inputs'
    $Inputs = @('.gitattributes', 'deps.lock', 'scripts/build-sdl3-ohos.ps1', 'scripts/sdl3-patchset-digest.mjs',
        'scripts/lib/sdl_candidate.py', 'scripts/check-sdl3-surface.mjs', 'scripts/lib/workspace-paths.ps1', 'scripts/lib/workspace-paths.mjs',
        "prebuilt/sdl3/upstream/$SeriesName", 'prebuilt/sdl3/upstream/source-headers.json')
    $Inputs += @($PatchsetReport.names | ForEach-Object { "prebuilt/sdl3/upstream/$_" })
    $Inputs += @($PatchsetReport.headerCopies | ForEach-Object { $_.file })
    $FrozenInputs = @($Inputs | Sort-Object -Unique)
    Confirm-FrozenRecipe $FrozenInputs
    $Role = if ($Controller) { 'controller' } else { 'window' }
    $ArtifactRevision = "SDL-$($Commit.Substring(0, 8))-amcl-$Role-$RecipeCommit"
    $CandidateReceipt.invocation.recipeCommit = $RecipeCommit
} else {
    $ArtifactRevision = if ($ActualPatchsetSha -eq $ExpectedPatchsetSha) { $Revision } else { "$Revision-amclps$ActualPatchsetSha" }
}
if ($Candidate) {
    $PatchInputs = @(); $Ordinal = 0
    foreach ($Name in $PatchsetReport.names) {
        $Identity = File-Identity (Join-Path (Split-Path -Parent $Series) $Name)
        $PatchInputs += [ordered]@{ ordinal = (++$Ordinal); name = [string]$Name; size = $Identity.size; sha256 = $Identity.sha256; path = $Identity.path }
    }
    $StableInputs = @($PatchInputs | ForEach-Object { [ordered]@{ ordinal = $_.ordinal; name = $_.name; size = $_.size; sha256 = $_.sha256 } })
    $CandidateReceipt.patchset = [ordered]@{ actualSha256 = $ActualPatchsetSha; lockedSha256 = $ExpectedPatchsetSha; artifactRevision = $ArtifactRevision; series = (File-Identity $Series); orderedInputs = $PatchInputs; inputListSha256 = (Text-Sha256 ($StableInputs | ConvertTo-Json -Depth 5 -Compress)) }
    if ($Controller) { $CandidateReceipt.patchset.controllerSeries = File-Identity (Join-Path (Split-Path -Parent $Series) 'series-controller') }
    $CandidateReceipt.source = [ordered]@{ repository = $SourceRepo; pin = $Commit; abiBase = $AbiBase; worktree = $null; worktreeHead = $null }
    $CandidateReceipt.lockedExpected = [ordered]@{ size = $ExpectedSize; sha256 = $ExpectedSha; patchsetSha256 = $ExpectedPatchsetSha; lockFile = (File-Identity $LockPath) }
    Write-CandidateReceipt
}

if ([string]::IsNullOrWhiteSpace($SourceRepo)) {
    $PreparedSource = Join-Path $ProjectRoot 'prebuilt\sdl3\sdl3_src'
    if (Test-Path -LiteralPath (Join-Path $PreparedSource '.git')) { $SourceRepo = $PreparedSource }
}
if ([string]::IsNullOrWhiteSpace($SourceRepo)) {
    throw 'SDL source repository not found; run bash setup_deps.sh or pass -SourceRepo'
}
$SourceRepo = [System.IO.Path]::GetFullPath($SourceRepo)

if (-not $OutputReserved) { Resolve-BuildOutput }

$Phase = 'source-pin'
if ($Candidate) { $CandidateReceipt.source.repository = $SourceRepo }
Invoke-Checked 'git' @('-C', $SourceRepo, 'cat-file', '-e', "$Commit`^{commit}")
if ($Candidate) { Invoke-Checked 'git' @('-C', $SourceRepo, 'cat-file', '-e', "$AbiBase`^{commit}") }
if (-not $OutputReserved) { New-Item -ItemType Directory -Path $BuildRoot | Out-Null }
$Worktree = Join-Path $BuildRoot 'source'
Invoke-Checked 'git' @('-C', $SourceRepo, 'worktree', 'add', '--detach', $Worktree, $Commit)
if ($Candidate) {
    $Head = ((Invoke-Checked 'git' @('-C', $Worktree, 'rev-parse', 'HEAD') -Capture) -join "`n").Trim()
    if ($Head -ne $Commit) { throw "SDL3 candidate worktree HEAD differs from precise source pin: $Head" }
    $CandidateReceipt.source.worktree = $Worktree; $CandidateReceipt.source.worktreeHead = $Head
}

$Phase = 'complete-ordered-patch-apply'
foreach ($name in $PatchsetReport.names) {
    $Patch = Join-Path (Split-Path -Parent $Series) $name
    if (-not (Test-Path -LiteralPath $Patch)) { throw "patch listed by series is missing: $Patch" }
    Invoke-Checked 'git' @('-C', $Worktree, 'apply', '--check', $Patch)
    Invoke-Checked 'git' @('-C', $Worktree, 'apply', $Patch)
}

# 按角色物化宿主 ABI 及共享 SDL 内部头，两套构建都按 LF 校验这些输入。
foreach ($Mapping in $PatchsetReport.headerCopies) {
    $Header = Join-Path $ProjectRoot $Mapping.file
    $Destination = Join-Path $Worktree $Mapping.destination
    if (Test-Path -LiteralPath $Destination) { throw "SDL public header collision: $Destination" }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Destination))
    $Body = [IO.File]::ReadAllText($Header).Replace("`r`n", "`n")
    [IO.File]::WriteAllText($Destination, $Body, [Text.UTF8Encoding]::new($false))
}

if ($Candidate) {
    $Python = if ($env:AMCL_PYTHON) { $env:AMCL_PYTHON } else { 'python' }
    $PairTool = Join-Path $ProjectRoot 'scripts\lib\sdl_candidate.py'
    $Headers = Join-Path $Worktree 'include\SDL3'
    $CandidateReceipt.source.headersSha256 = ((Invoke-Checked $Python @('-B', $PairTool, 'headers', $Headers) -Capture) -join '').Trim()
    if ($Controller) {
        $PeerArgs = @('-B', $PairTool, 'window', $MainCandidateReceipt, $Commit, $CandidateReceipt.source.headersSha256)
        $Peer = ((Invoke-Checked $Python $PeerArgs -Capture) -join '').Trim()
        $CandidateReceipt.windowPeer = File-Identity $Peer
    }
}

$Phase = 'patched-source-gates'
if (-not $Controller) {
    Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts/check-desktop-runtime.mjs'), '--sdl-repo', $Worktree)
    Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts/check-sdl3-multiwindow-contract.mjs'), '--repo', $Worktree)
    Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts/check-sdl3-video-callbacks.mjs'), '--repo', $Worktree)
    Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts/check-sdl3-presentation-contract.mjs'), '--repo', $Worktree)
    Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts/check-sdl3-text-session-contract.mjs'))
}

$Phase = 'sdk-toolchain'
$Hwsdk = Resolve-NativeSdk

$Native = Join-Path $Hwsdk 'native'
$Cmake = Join-Path $Native 'build-tools\cmake\bin\cmake.exe'
$Ninja = Join-Path $Native 'build-tools\cmake\bin\ninja.exe'
$Toolchain = Join-Path $Native 'build\cmake\ohos.toolchain.cmake'
if ($Candidate) {
    $SdkTools = [ordered]@{}
    foreach ($Tool in @('llvm\bin\clang.exe', 'llvm\bin\clang++.exe', 'llvm\bin\ld.lld.exe', 'llvm\bin\llvm-ar.exe', 'llvm\bin\llvm-strip.exe', 'build-tools\cmake\bin\cmake.exe', 'build-tools\cmake\bin\ninja.exe', 'build\cmake\ohos.toolchain.cmake')) {
        $SdkTools[$Tool] = File-Identity (Join-Path $Native $Tool)
    }
    $CandidateReceipt.sdk = [ordered]@{ root = $Hwsdk; tools = $SdkTools }
    Write-CandidateReceipt
}
$Build = Join-Path $Worktree 'build-amcl'
$CmakeArgs = @(
    '-S', $Worktree,
    '-B', $Build,
    '-G', 'Ninja',
    "-DCMAKE_TOOLCHAIN_FILE:FILEPATH=$Toolchain",
    "-DCMAKE_MAKE_PROGRAM:FILEPATH=$Ninja",
    '-DCMAKE_BUILD_TYPE:STRING=Release',
    '-DOHOS_ARCH=arm64-v8a',
    '-DSDL_TEST_LIBRARY=OFF','-DSDL_TESTS=OFF','-DSDL_EXAMPLES=OFF','-DSDL_STATIC=OFF','-DSDL_SHARED=ON',
    '-DCMAKE_PLATFORM_NO_VERSIONED_SONAME:BOOL=ON',
    "-DSDL_REVISION:STRING=$ArtifactRevision"
)
# 控制器无需 GPU 设备。公共 SDL ABI 保留，而该实例不能申请图形设备。
if ($Controller) { $CmakeArgs += '-DSDL_GPU:BOOL=OFF' } else { $CmakeArgs += @('-DSDL_GPU:BOOL=ON','-DSDL_AMCL_DESKTOP_HOST:BOOL=ON') }
$Phase = 'sdk-cmake-configure'
Invoke-Checked $Cmake $CmakeArgs
if ($Candidate) {
    # 记录CMake真正选中的编译器，而不把“SDK中存在clang”冒充“本产物用了它”。
    # OHOS toolchain把编译器设为普通变量，CMakeCache可不包含这两个字段；生成的
    # CMakeC/CXXCompiler.cmake是此次configure确认的语言配置。只读取数据，不执行它。
    # 同一语言必须恰有一个配置和一个实际路径，旧版/重复目录或空字段都不能假确认。
    $CachePath = Join-Path $Build 'CMakeCache.txt'
    $EffectiveTools = [ordered]@{}
    $CompilerConfigurations = [ordered]@{}
    foreach ($Language in @('C', 'CXX')) {
        $CompilerFiles = @(Get-ChildItem -Path (Join-Path $Build "CMakeFiles\*\CMake${Language}Compiler.cmake") -File)
        # 官方 SDL 的 OHOS 角色可全用 C。若 Ninja 实际生成 C++ 编译边，仍须证明其编译器。
        if ($Language -eq 'CXX' -and $CompilerFiles.Count -eq 0 -and
            -not (Select-String -LiteralPath (Join-Path $Build 'build.ninja') -Pattern '^build .+: CXX_COMPILER' -Quiet)) { continue }
        if ($CompilerFiles.Count -ne 1) { throw "Candidate requires one generated $Language compiler configuration" }
        $Key = "CMAKE_${Language}_COMPILER"
        $CompilerMatches = @([regex]::Matches([IO.File]::ReadAllText($CompilerFiles[0].FullName),
            '(?m)^set\(' + [regex]::Escape($Key) + '\s+"([^"\r\n]+)"\)\s*$'))
        if ($CompilerMatches.Count -ne 1) { throw "Candidate generated $Language compiler path is missing or ambiguous" }
        $EffectiveTools[$Key] = File-Identity $CompilerMatches[0].Groups[1].Value
        $CompilerConfigurations[$Language] = File-Identity $CompilerFiles[0].FullName
    }
    foreach ($Key in @('CMAKE_LINKER', 'CMAKE_AR', 'CMAKE_RANLIB')) {
        $CacheLine = Get-Content -LiteralPath $CachePath | Where-Object { $_ -match ('^' + [regex]::Escape($Key) + ':(?:FILEPATH|STRING)=') } | Select-Object -First 1
        if ($CacheLine) { $EffectiveTools[$Key] = File-Identity ($CacheLine -replace '^[^=]+=','') }
    }
    if (-not $EffectiveTools.Contains('CMAKE_C_COMPILER')) { throw 'Candidate CMake configuration does not prove the selected C compiler' }
    $CandidateReceipt.sdk.effectiveTools = $EffectiveTools
    $CandidateReceipt.sdk.compilerConfigurations = $CompilerConfigurations
    $CandidateReceipt.sdk.cmakeCache = File-Identity $CachePath
    Write-CandidateReceipt
}
$Phase = 'sdk-ninja-build'
Invoke-Checked $Ninja @('-C', $Build, '-j', '8', 'SDL3-shared')

$Artifact = Join-Path $Build $LibraryName
if (-not (Test-Path -LiteralPath $Artifact)) { throw "SDL3 artifact missing: $Artifact" }
$ActualSize = (Get-Item -LiteralPath $Artifact).Length
$ActualSha = (Get-FileHash -LiteralPath $Artifact -Algorithm SHA256).Hash.ToLowerInvariant()
if (-not $Candidate -and ($ActualSize -ne $ExpectedSize -or $ActualSha -ne $ExpectedSha)) {
    throw "SDL3 artifact mismatch: size=$ActualSize sha256=$ActualSha; expected size=$ExpectedSize sha256=$ExpectedSha"
}
# 用同一套 SDK 生成包内形态，分别核对符号剥离前后两个原件。
$Stripped = Join-Path $BuildRoot $LibraryName
Invoke-Checked (Join-Path $Native 'llvm\bin\llvm-strip.exe') @('--strip-all', '-o', $Stripped, $Artifact)
$HapIdentity = File-Identity $Stripped
if (-not $Candidate -and ($HapIdentity.size -ne $ExpectedHapSize -or $HapIdentity.sha256 -ne $ExpectedHapSha)) {
    throw "SDL3 stripped artifact mismatch: size=$($HapIdentity.size) sha256=$($HapIdentity.sha256); expected size=$ExpectedHapSize sha256=$ExpectedHapSha"
}
if ($Candidate) {
    $CandidateReceipt.artifact = [ordered]@{ path = $Artifact; size = $ActualSize; sha256 = $ActualSha; revision = $ArtifactRevision; patchsetMarkerVerified = $false }
    $CandidateReceipt.artifact.stripped = $HapIdentity
    # 不只相信CMake参数：用同一个生产marker检查器核实际ELF确含当前完整ordered recipe身份。
    $Phase = 'candidate-embedded-revision'
    $MarkerCheck = "import fs from 'node:fs';if(!fs.readFileSync(process.argv[1]).includes(Buffer.from(process.argv[2]+'\0')))throw Error('candidate embedded SDL revision missing');"
    Invoke-Checked 'node' @('--input-type=module', '-e', $MarkerCheck, $Artifact, $ArtifactRevision)
    $CandidateReceipt.artifact.patchsetMarkerVerified = $true
}

$Phase = 'final-abi-layout-surface-launch-gates'
Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts\check-sdl3-abi.mjs'), '--repo', $Worktree, '--base', $AbiBase, '--head', $Commit)
Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts\check-sdl3-layout.mjs'), '--repo', $Worktree, '--sdk', $Hwsdk)
$SurfaceArguments = @(
    (Join-Path $ProjectRoot 'scripts\check-sdl3-surface.mjs'),
    '--so', $Artifact,
    '--jar', (Join-Path $ProjectRoot 'prebuilt\lwjgl3\jars\lwjgl-sdl.jar')
)
if ($Controller) {
    if (-not $Candidate) { $Peer = Join-Path $ProjectRoot 'entry\libs\arm64-v8a\libSDL3.so' }
    $SurfaceArguments += @('--controller', '--main-so', $Peer)
}
Invoke-Checked 'node' $SurfaceArguments
Invoke-Checked 'node' @((Join-Path $ProjectRoot 'scripts\check-sdl3-launch-contract.mjs'))

if ($Candidate) {
    # 成功前再核当前实际输入，发现构建中漂移则失败，不给新旧recipe混合产物签发候选完成。
    $Phase = 'candidate-input-consistency'
    if ($RecipeCommit) { Confirm-FrozenRecipe $FrozenInputs }
    $FinalPatchset = ((Invoke-Checked 'node' (@($DigestScript) + $DigestArguments) -Capture) -join "`n") | ConvertFrom-Json
    if ($FinalPatchset.sha256 -ne $ActualPatchsetSha) { throw 'SDL3 patch inputs changed during candidate build' }
    foreach ($Input in $CandidateReceipt.patchset.orderedInputs) {
        $Now = File-Identity $Input.path
        if ($Now.sha256 -ne $Input.sha256 -or $Now.size -ne $Input.size) { throw "SDL3 patch input changed during candidate build: $($Input.name)" }
    }
    if ($Controller) {
        $VerifiedPeer = ((Invoke-Checked $Python $PeerArgs -Capture) -join '').Trim()
        if ($VerifiedPeer -ne $Peer -or (File-Identity $Peer).sha256 -ne $CandidateReceipt.windowPeer.sha256) {
            throw 'Paired window candidate changed during verification'
        }
    }
    $FinalArtifact = File-Identity $Artifact
    if ($FinalArtifact.sha256 -ne $ActualSha -or $FinalArtifact.size -ne $ActualSize) { throw 'SDL3 candidate artifact changed during verification' }
    $CandidateReceipt.state = 'VerifiedCandidate'; $CandidateReceipt.finishedAt = (Get-Date).ToString('o')
    Write-CandidateReceipt
    Write-Host "[sdl3-build] CANDIDATE VERIFIED $ActualSize bytes $ActualSha (not a locked delivery artifact)"
    Write-Host "[sdl3-build] candidate receipt: $CandidateReceiptPath"
}

if ($Deploy) {
    $Destination = Join-Path $ProjectRoot ('entry\libs\arm64-v8a\' + $LibraryName)
    $TempDestination = "$Destination.amcl-new"
    Copy-Item -LiteralPath $Artifact -Destination $TempDestination -Force
    Move-Item -LiteralPath $TempDestination -Destination $Destination -Force
    Write-Host "[sdl3-build] deployed exact artifact -> $Destination"
}

if (-not $Candidate) { Write-Host "[sdl3-build] PASS $ActualSize bytes $ActualSha; stripped $($HapIdentity.size) bytes $($HapIdentity.sha256)" }
Write-Host "[sdl3-build] artifact: $Artifact"
} catch {
    if ($Candidate -and $null -ne $CandidateReceipt) {
        $CandidateReceipt.state = 'Failed'; $CandidateReceipt.finishedAt = (Get-Date).ToString('o')
        $CandidateReceipt.error = [ordered]@{ phase = $Phase; message = $_.Exception.Message; type = $_.Exception.GetType().FullName }
        Write-CandidateReceipt
    }
    throw
}

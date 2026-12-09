<#
.SYNOPSIS
    Build the Windows binaries and upload them to the DRAFT GitHub release.

.DESCRIPTION
    .\script\publish.ps1 [options]

    1. checks that the work tree is a clean checkout of the tag <version> of the
       official repository (the tag is pushed by script/publish.sh on Linux)
    2. checks that the draft release <version> exists (made by script/publish.sh)
    3. runs script\release.ps1 (8.4/8.5 x NTS/TS by default)
    4. uploads php_pdo_cubrid-<version>-<x.y>-<nts|ts>-vs17-x86_64.zip(.sha256) to the
       draft, replacing files of the same name

    Publishing the draft (as a pre-release or a release) is done by hand:
        gh release edit <version> --repo CUBRID/cubrid-pdo --draft=false --prerelease

    <version> is PDO_CUBRID_VERSION of pdo_cubrid_version.h. Requirements: gh (GitHub
    CLI, "gh auth login" with write access to the repository) and the requirements
    of build_win.ps1. To prepare the checkout:
        git fetch https://github.com/CUBRID/cubrid-pdo.git tag <version>
        git checkout <version>
        git submodule update --init

.PARAMETER Remote
    git URL of the official repository (default: https://github.com/CUBRID/cubrid-pdo.git).

.PARAMETER Targets
    PHP versions to build: 84, 85 (default: all). Passed to release.ps1.

.PARAMETER Flavors
    nts, ts (default: both). Passed to release.ps1.

.PARAMETER PhpSdk
    Existing php-sdk-binary-tools directory. Passed to release.ps1.

.PARAMETER Clean
    Build from scratch. Passed to release.ps1.

.PARAMETER SkipBuild
    Do not build; upload the files already in script\release.

.PARAMETER DryRun
    Do the checks and build, but do not upload.

.PARAMETER Yes
    Do not ask for confirmation.

.EXAMPLE
    .\script\publish.ps1
    .\script\publish.ps1 -Targets 85 -Flavors nts -DryRun
    .\script\publish.ps1 -SkipBuild
#>

param(
    [string]$Remote,
    [ValidateSet('84', '85')]
    [string[]]$Targets = @('84', '85'),
    [ValidateSet('nts', 'ts')]
    [string[]]$Flavors = @('nts', 'ts'),
    [string]$PhpSdk,
    [switch]$Clean,
    [switch]$SkipBuild,
    [switch]$DryRun,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'

# ---- per-driver settings ----------------------------------------------------
$ExtName = 'pdo_cubrid'
$Repo = 'CUBRID/cubrid-pdo'
$VersionHeader = 'pdo_cubrid_version.h'
$VersionMacro = 'PDO_CUBRID_VERSION'
# -----------------------------------------------------------------------------

if (-not $Remote) { $Remote = "https://github.com/$Repo.git" }
$Root = Split-Path $PSScriptRoot -Parent
$OutputDir = Join-Path $PSScriptRoot 'release'

function Info([string]$Message) { Write-Host "[INFO] $Message" }
function Fail([string]$Message) { Write-Host "[ERROR] $Message" -ForegroundColor Red; exit 1 }

# Run a native command and capture its output without turning its stderr into
# PowerShell errors (Windows PowerShell 5.1 does that when stderr is redirected).
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2>$null
        return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (($out | Out-String).Trim()) }
    } finally {
        $ErrorActionPreference = $old
    }
}

foreach ($tool in @('git', 'gh')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool not found" }
}

# ---- version ----------------------------------------------------------------
$header = Get-Content (Join-Path $Root $VersionHeader) -Raw
if ($header -notmatch "#define\s+$VersionMacro\s+`"(\d+\.\d+\.\d+\.\d+)`"") {
    Fail "cannot read $VersionMacro from $VersionHeader"
}
$Version = $Matches[1]
$Tag = $Version
Info "release : $Repo $Tag"

# ---- the work tree must be a clean checkout of the tag ----------------------
$r = Invoke-Native git @('-C', $Root, 'status', '--porcelain', '--untracked-files=no', '--ignore-submodules=dirty')
if ($r.Code -ne 0) { Fail "git status failed" }
if ($r.Out) { Fail "the work tree has uncommitted changes:`n$($r.Out)" }

Info "fetch   : $Remote tag $Tag"
$r = Invoke-Native git @('-C', $Root, 'ls-remote', '--tags', $Remote)
if ($r.Code -ne 0) { Fail "cannot read the tags of $Remote" }
$remoteCommit = $null
foreach ($line in ($r.Out -split "`r?`n")) {
    $f = $line -split "`t"
    if ($f.Count -lt 2) { continue }
    if ($f[1] -eq "refs/tags/$Tag^{}") { $remoteCommit = $f[0]; break }   # annotated tag
    if ($f[1] -eq "refs/tags/$Tag") { $remoteCommit = $f[0] }
}
if (-not $remoteCommit) { Fail "tag $Tag is not in $Remote (run script/publish.sh on Linux first)" }

$head = (Invoke-Native git @('-C', $Root, 'rev-parse', 'HEAD')).Out
if ($head -ne $remoteCommit) {
    Fail ("HEAD ($($head.Substring(0, 7))) is not tag $Tag ($($remoteCommit.Substring(0, 7))) of $Remote. Check it out:`n" +
          "    git fetch $Remote tag $Tag`n    git checkout $Tag`n    git submodule update --init")
}

$r = Invoke-Native git @('-C', $Root, 'submodule', 'status', 'cci-src')
if ($r.Code -ne 0 -or -not $r.Out) { Fail "cci-src not found (git submodule update --init)" }
if ($r.Out -match '^[-+U]') { Fail "cci-src is not at the commit of tag $Tag (git submodule update --init):`n$($r.Out)" }
Info "commit  : $($head.Substring(0, 7)) (tag $Tag), cci-src $($r.Out.Substring(1, 7))"

# ---- draft release ----------------------------------------------------------
if (-not $DryRun) {
    $r = Invoke-Native gh @('auth', 'status', '--hostname', 'github.com')
    if ($r.Code -ne 0) { Fail "gh is not logged in (gh auth login)" }
    $r = Invoke-Native gh @('release', 'view', $Tag, '--repo', $Repo, '--json', 'isDraft', '--jq', '.isDraft')
    if ($r.Code -ne 0) { Fail "release $Tag of $Repo not found (run script/publish.sh on Linux first)" }
    if ($r.Out -ne 'true') { Fail "release $Tag of $Repo is already published; files are uploaded only to a draft" }
    Info "release : draft $Tag exists"
}

$names = @()
foreach ($t in $Targets) {
    foreach ($fl in $Flavors) {
        $names += "php_$ExtName-$Version-$($t.Substring(0, 1)).$($t.Substring(1))-$fl-vs17-x86_64.zip"
    }
}
Info "files   : $($names -join ', ')"

if (-not $DryRun -and -not $Yes) {
    $answer = Read-Host 'Continue? [y/N]'
    if ($answer -notmatch '^(y|yes)$') { Fail 'cancelled' }
}

# ---- build ------------------------------------------------------------------
if (-not $SkipBuild) {
    $releaseArgs = @{ Targets = $Targets; Flavors = $Flavors; OutputDir = $OutputDir }
    if ($PhpSdk) { $releaseArgs.PhpSdk = $PhpSdk }
    if ($Clean) { $releaseArgs.Clean = $true }
    & (Join-Path $PSScriptRoot 'release.ps1') @releaseArgs
}

$files = @()
foreach ($n in $names) {
    $zip = Join-Path $OutputDir $n
    $sum = "$zip.sha256"
    foreach ($f in @($zip, $sum)) {
        if (-not (Test-Path $f)) { Fail "$f not found" }
    }
    $expected = ((Get-Content $sum -Raw) -split '\s+')[0]
    $actual = (Get-FileHash -Algorithm SHA256 -Path $zip).Hash.ToLowerInvariant()
    if ($expected -ne $actual) { Fail "checksum mismatch: $zip" }
    $files += $zip, $sum
}

if ($DryRun) {
    Info 'dry run : not uploading:'
    $files | ForEach-Object { Write-Host "          $_" }
    exit 0
}

# ---- upload -----------------------------------------------------------------
& gh release upload $Tag --repo $Repo --clobber @files
if ($LASTEXITCODE -ne 0) { Fail 'gh release upload failed' }

Write-Host ''
Info "uploaded to the draft release $Tag of ${Repo}:"
& gh release view $Tag --repo $Repo --json assets --jq '.assets[] | "          \(.name)  \(.size)"'
Write-Host ''
Info 'next    : check the files and publish the draft:'
Info "          gh release edit $Tag --repo $Repo --draft=false --prerelease"

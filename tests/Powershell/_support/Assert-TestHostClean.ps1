# tests/Powershell/_support/Assert-TestHostClean.ps1
#
# Post-run check for a guarded Pester run (AR-72). Run it as its own process after
# every Pester step, so $env:TEMP here is the host's real temp directory again.
#
# Fails (exit 1) when:
#   - the checkout changed: any `git status --porcelain --untracked-files=all` line
#     other than an untracked file named in -IgnoreUntracked (the run's own test
#     result files);
#   - a file under a -WatchRoot was written since the guard started, outside the
#     sandbox (the guard redirects TEMP, so nothing should land there).
# Reports, without failing, files written since the guard started under a
# -ResidualRoot: the known literal 'C:\ProgramData\AzureArcFramework' log
# defaults the guard cannot redirect (deferred, AD-4).
# Fails if the guard never ran (no start marker), so a removed guard is not
# reported as a clean host.

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$RepoRoot,

    [Parameter(Mandatory)]
    [string]$SandboxRoot,

    [string[]]$IgnoreUntracked = @(),

    [string[]]$WatchRoot = @(),

    [string[]]$ResidualRoot = @()
)

$ErrorActionPreference = 'Stop'

$marker = Join-Path $SandboxRoot 'started-utc.txt'
if (-not (Test-Path -LiteralPath $marker)) {
    Write-Host "PROBLEM: no guard marker at '$marker'; the Pester steps did not call Enable-HostMutationGuard."
    exit 1
}
# File times can trail the marker slightly; a small margin avoids missing writes.
$since = [DateTime]::Parse((Get-Content -LiteralPath $marker -Raw).Trim(), $null, [System.Globalization.DateTimeStyles]::RoundtripKind).AddSeconds(-2)
$sandboxFull = [System.IO.Path]::GetFullPath($SandboxRoot).TrimEnd('\') + '\'

function Get-FilesWrittenSince {
    param([string]$Root)
    if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root)) { return @() }
    @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LastWriteTimeUtc -ge $since -and
            -not $_.FullName.StartsWith($sandboxFull, [System.StringComparison]::OrdinalIgnoreCase)
        })
}

$problems = [System.Collections.Generic.List[string]]::new()

# 1. The checkout.
$treeLines = @(git -C $RepoRoot status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) {
    $problems.Add("git status failed with exit code $LASTEXITCODE")
}
$ignoredLines = @($IgnoreUntracked | ForEach-Object { "?? $_" })
foreach ($line in $treeLines) {
    if ($line -and ($ignoredLines -notcontains $line)) {
        $problems.Add("Checkout changed by the test run: $line")
    }
}

# 2. Watched roots, such as the real TEMP.
foreach ($root in $WatchRoot) {
    foreach ($file in (Get-FilesWrittenSince -Root $root)) {
        $problems.Add("Written outside the sandbox: $($file.FullName)")
    }
}

# 3. Known residual roots: reported only.
foreach ($root in $ResidualRoot) {
    $residual = @(Get-FilesWrittenSince -Root $root)
    if ($residual.Count -gt 0) {
        Write-Host "::warning::$($residual.Count) file(s) written under '$root' (literal log-path defaults in src; deferred, AD-4)."
        $residual | ForEach-Object { Write-Host "  residual: $($_.FullName)" }
    }
}

if ($problems.Count -gt 0) {
    $problems | ForEach-Object { Write-Host "PROBLEM: $_" }
    Write-Host "::error::The Pester run changed the checkout or wrote outside its sandbox ($($problems.Count) problem(s))."
    exit 1
}

Write-Host "Host check passed: checkout unchanged and nothing written outside the sandbox under: $($WatchRoot -join ', ')."
exit 0

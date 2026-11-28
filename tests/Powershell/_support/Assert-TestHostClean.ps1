# tests/Powershell/_support/Assert-TestHostClean.ps1
#
# Post-run check for a guarded Pester run (AR-72). Run it as its own process after
# every Pester step, so $env:TEMP here is the host's real temp directory again.
#
# Fails (exit 1) when:
#   - the checkout changed: any line of `git status --porcelain --ignored
#     --untracked-files=all` that is not in the baseline the guard recorded,
#     except an untracked or ignored file named in -IgnoreUntracked (the run's own
#     result files). Ignored paths count: src defaults such as .\Logs,
#     .\Diagnostics and .\Backup are gitignored and resolve inside the checkout;
#   - a file under a -WatchRoot (outside the sandbox and outside every
#     -ResidualRoot) was written or created since the guard started;
#   - a -WatchRoot is empty, or the guard never ran (no marker or baseline), so a
#     disabled check is never reported as a clean host. A -WatchRoot that does not
#     exist is reported and skipped: nothing can have been written under it.
# Reports, without failing, files written since the guard started under a
# -ResidualRoot: the literal 'C:\ProgramData\AzureArcFramework\Logs' log defaults
# the guard cannot redirect (deferred, AD-4).
#
# Limits: a timestamp scan cannot see files written and deleted during the run,
# content changes to an ignored file that already existed, or areas outside the
# given roots (registry, other profile folders).

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$RepoRoot,

    [Parameter(Mandatory)]
    [string]$SandboxRoot,

    [Parameter(Mandatory)]
    [string[]]$WatchRoot,

    [string[]]$IgnoreUntracked = @(),

    [string[]]$ResidualRoot = @()
)

$ErrorActionPreference = 'Stop'
$problems = [System.Collections.Generic.List[string]]::new()

function ConvertTo-DirPrefix {
    param([string]$Path)
    [System.IO.Path]::GetFullPath($Path).TrimEnd('\') + '\'
}

$marker = Microsoft.PowerShell.Management\Join-Path $SandboxRoot 'started-utc.txt'
$baselineFile = Microsoft.PowerShell.Management\Join-Path $SandboxRoot 'checkout-baseline.txt'
if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $marker) -or
    -not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $baselineFile)) {
    Microsoft.PowerShell.Utility\Write-Host "PROBLEM: no guard marker or checkout baseline under '$SandboxRoot'; the Pester steps did not call Enable-HostMutationGuard."
    exit 1
}
# File times can trail the marker slightly; a small margin avoids missing writes.
$since = [DateTime]::Parse((Microsoft.PowerShell.Management\Get-Content -LiteralPath $marker -Raw).Trim(), $null, [System.Globalization.DateTimeStyles]::RoundtripKind).AddSeconds(-2)
$excluded = @((ConvertTo-DirPrefix $SandboxRoot)) + @($ResidualRoot | Where-Object { $_ } | ForEach-Object { ConvertTo-DirPrefix $_ })

function Get-FilesWrittenSince {
    param([string]$Root, [string[]]$Exclude)
    @(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue |
        Microsoft.PowerShell.Core\Where-Object {
            $file = $_
            ($file.LastWriteTimeUtc -ge $since -or $file.CreationTimeUtc -ge $since) -and
            -not ($Exclude | Microsoft.PowerShell.Core\Where-Object { $file.FullName.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) })
        })
}

# 1. The checkout, including gitignored paths, against the guard's baseline.
$baseline = @(Microsoft.PowerShell.Management\Get-Content -LiteralPath $baselineFile -Encoding utf8 | Microsoft.PowerShell.Core\Where-Object { $_ })
$current = @(git -C $RepoRoot status --porcelain --ignored --untracked-files=all)
if ($LASTEXITCODE -ne 0) {
    $problems.Add("git status failed with exit code $LASTEXITCODE")
}
$allowed = @($IgnoreUntracked | Microsoft.PowerShell.Core\ForEach-Object { "?? $_"; "!! $_" })
foreach ($line in $current) {
    if ($line -and ($baseline -notcontains $line) -and ($allowed -notcontains $line)) {
        $problems.Add("Checkout changed by the test run: $line")
    }
}

# 2. Watched roots, such as the real TEMP.
foreach ($root in $WatchRoot) {
    if ([string]::IsNullOrWhiteSpace($root)) {
        $problems.Add('Watch root is empty; the check cannot cover it.')
        continue
    }
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $root)) {
        # Nothing can have been written under a directory that does not exist.
        Microsoft.PowerShell.Utility\Write-Host "Watch root '$root' does not exist; nothing was written there."
        continue
    }
    foreach ($file in (Get-FilesWrittenSince -Root $root -Exclude $excluded)) {
        $problems.Add("Written outside the sandbox: $($file.FullName)")
    }
}

# 3. Known residual roots: reported only.
foreach ($root in $ResidualRoot) {
    if ([string]::IsNullOrWhiteSpace($root) -or -not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $root)) { continue }
    $residual = @(Get-FilesWrittenSince -Root $root -Exclude @((ConvertTo-DirPrefix $SandboxRoot)))
    if ($residual.Count -gt 0) {
        Microsoft.PowerShell.Utility\Write-Host "::warning::$($residual.Count) file(s) written under '$root' (literal log-path defaults in src; deferred, AD-4)."
        $residual | Microsoft.PowerShell.Core\ForEach-Object { Microsoft.PowerShell.Utility\Write-Host "  residual: $($_.FullName)" }
    }
}

if ($problems.Count -gt 0) {
    $problems | Microsoft.PowerShell.Core\ForEach-Object { Microsoft.PowerShell.Utility\Write-Host "PROBLEM: $_" }
    Microsoft.PowerShell.Utility\Write-Host "::error::The Pester run changed the checkout or wrote outside its sandbox ($($problems.Count) problem(s))."
    exit 1
}

Microsoft.PowerShell.Utility\Write-Host "Host check passed: checkout matches its baseline (ignored files included) and nothing was written outside the sandbox under: $($WatchRoot -join ', ')."
exit 0

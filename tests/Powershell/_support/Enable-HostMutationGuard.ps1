# tests/Powershell/_support/Enable-HostMutationGuard.ps1
#
# Run-level sandbox for a Pester run (AR-72). Dot-source this file and call
# Enable-HostMutationGuard in the same process before Pester is imported and run.
# Pester runs only on CI runners or a disposable VM; never on a workstation.
#
# It redirects TEMP and TMP to <SandboxRoot>\temp for the rest of the process, so
# framework code that writes temporary files or the Write-Log fallback log
# ($env:TEMP\AzureArcFramework\Default.log) writes into the sandbox instead of the
# host's real temp directory. [System.IO.Path]::GetTempPath() reads TMP first,
# so both are set. Child processes (Python helpers) inherit the redirect, and
# PYTHONDONTWRITEBYTECODE keeps them from writing __pycache__ into the checkout.
#
# The sandbox is one directory for the whole run, not a per-file $TestDrive:
# TEMP is process-wide, and $TestDrive is deleted when each test file ends.
#
# It does not set $global:AzureArcFramework_LogPath, because tests assert on how
# the code under test initialises it. It cannot redirect the literal
# 'C:\ProgramData\AzureArcFramework\Logs\...' $LogPath defaults in src; those need
# a central log-root helper (deferred, AD-4). Assert-TestHostClean.ps1 reports them.
#
# The first call writes <SandboxRoot>\started-utc.txt and a baseline of
# `git status --porcelain --ignored --untracked-files=all` for -RepoRoot; later
# calls (for example from a second Pester step) keep both, so the post-run check
# covers every step. Cmdlets are module-qualified so that global function stubs
# left behind by earlier test files cannot shadow them.

function Enable-HostMutationGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SandboxRoot,

        [string]$RepoRoot = (Microsoft.PowerShell.Management\Get-Location).Path
    )

    $tempDir = Microsoft.PowerShell.Management\Join-Path $SandboxRoot 'temp'
    $null = Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $tempDir -Force

    $marker = Microsoft.PowerShell.Management\Join-Path $SandboxRoot 'started-utc.txt'
    $baseline = Microsoft.PowerShell.Management\Join-Path $SandboxRoot 'checkout-baseline.txt'
    if (-not (Microsoft.PowerShell.Management\Test-Path -LiteralPath $marker)) {
        $lines = @(git -C $RepoRoot status --porcelain --ignored --untracked-files=all)
        if ($LASTEXITCODE -ne 0) { throw "git status failed in '$RepoRoot' (exit $LASTEXITCODE); cannot record the checkout baseline." }
        Microsoft.PowerShell.Management\Set-Content -LiteralPath $baseline -Value $lines -Encoding utf8
        Microsoft.PowerShell.Management\Set-Content -LiteralPath $marker -Value ([DateTime]::UtcNow.ToString('o')) -Encoding ascii
    }

    $state = [pscustomobject]@{
        OriginalTemp = $env:TEMP
        OriginalTmp  = $env:TMP
        SandboxTemp  = (Microsoft.PowerShell.Management\Resolve-Path -LiteralPath $tempDir).Path
        StartedUtc   = [DateTime]::Parse((Microsoft.PowerShell.Management\Get-Content -LiteralPath $marker -Raw).Trim(), $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
    }

    $env:TEMP = $state.SandboxTemp
    $env:TMP = $state.SandboxTemp
    $env:PYTHONDONTWRITEBYTECODE = '1'

    Microsoft.PowerShell.Utility\Write-Host "Host mutation guard: TEMP and TMP redirected from '$($state.OriginalTemp)' to '$($state.SandboxTemp)'."
    return $state
}

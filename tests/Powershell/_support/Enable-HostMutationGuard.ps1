# tests/Powershell/_support/Enable-HostMutationGuard.ps1
#
# Run-level sandbox for a Pester run (AR-72). Dot-source this file and call
# Enable-HostMutationGuard in the same process, before Invoke-Pester. Pester runs
# only on CI runners or a disposable VM; never on a workstation.
#
# It redirects TEMP and TMP to <SandboxRoot>\temp for the rest of the process, so
# framework code that writes temporary files or the Write-Log fallback log
# ($env:TEMP\AzureArcFramework\Default.log) writes into the sandbox instead of the
# host's real temp directory. [System.IO.Path]::GetTempPath() reads TMP first,
# so both are set. Child processes (Python helpers) inherit the redirect.
#
# The sandbox is one directory for the whole run, not a per-file $TestDrive:
# TEMP is process-wide, and $TestDrive is deleted when each test file ends.
#
# It does not set $global:AzureArcFramework_LogPath, because tests assert on how
# the code under test initialises it. It cannot redirect the literal
# 'C:\ProgramData\AzureArcFramework\...' $LogPath defaults in src; those need a
# central log-root helper (deferred, AD-4). Assert-TestHostClean.ps1 reports them.
#
# The first call writes <SandboxRoot>\started-utc.txt; later calls (for example
# from a second Pester step) keep it, so the post-run check covers every step.

function Enable-HostMutationGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SandboxRoot
    )

    $tempDir = Join-Path $SandboxRoot 'temp'
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    $marker = Join-Path $SandboxRoot 'started-utc.txt'
    if (-not (Test-Path -LiteralPath $marker)) {
        [DateTime]::UtcNow.ToString('o') | Set-Content -LiteralPath $marker -Encoding ascii
    }

    $state = [pscustomobject]@{
        OriginalTemp = $env:TEMP
        OriginalTmp  = $env:TMP
        SandboxTemp  = (Resolve-Path -LiteralPath $tempDir).Path
        StartedUtc   = [DateTime]::Parse((Get-Content -LiteralPath $marker -Raw).Trim(), $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
    }

    $env:TEMP = $state.SandboxTemp
    $env:TMP = $state.SandboxTemp

    Write-Host "Host mutation guard: TEMP and TMP redirected from '$($state.OriginalTemp)' to '$($state.SandboxTemp)'."
    return $state
}

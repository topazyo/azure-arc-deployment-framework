# tests/Powershell/_support/Import-FrameworkModule.ps1
#
# Module-mode test harness (AR-85). Invoke-InFramework runs a script block against
# the real AzureArcFramework.psd1, imported the way users import it (no
# dot-sourcing), so the module's Set-StrictMode -Version Latest applies.
#
# Every call runs in a fresh child process, because the shared Pester session is
# not a clean module session: earlier test files set framework globals
# ($global:AzureArcFramework_LogPath/_LogLevel) and leave global stubs of core
# cmdlets (Get-Process, Test-Path, Add-Content, ...). In the child:
#   - every ARC_* and AZUREARC_* environment variable is removed, so test hooks
#     set by other files (ARC_DIAG_TESTDATA, ARC_AI_FORCE_MOCKS, ...) do not change
#     the code path; TEMP/TMP are inherited, so the PR-11 sandbox still applies;
#   - the working directory is -WorkingDirectory (a sandbox or TestDrive path), so
#     relative defaults such as .\Logs or .\Diagnostics never land in the checkout;
#   - -PresetLogGlobals sets $global:AzureArcFramework_LogPath/_LogLevel first, to
#     look past the unset-global defect (AR-14);
#   - the Az context is emptied for the child process only, so a cached user login
#     is never used.
# Network: the calls in ModuleModeCalls.ps1 use names under the reserved .invalid
# domain (RFC 6761) and a closed loopback port, so nothing reaches a real host.
#
# The child runs in the shell of the caller: pwsh in CI's Pester run.
# The child is started with System.Diagnostics.Process (cannot be shadowed by a
# leaked stub), killed after -TimeoutSeconds, and reports through a JSON file.
#
# The script block runs with $ErrorActionPreference = 'Stop', so a non-terminating
# error inside an export also counts as 'Threw': a smoke test asks whether the
# call completes cleanly.
#
# Result: Outcome is 'Returned', 'Threw', 'Timeout', 'LaunchFailed' or 'SetupFailed'
# (Az context could not be emptied; the call did not run), with ErrorId, Message,
# OutputType, Output (first object, depth-2 JSON), OutputError and StdErr.

function Get-FrameworkManifestPath {
    [System.IO.Path]::GetFullPath((Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1'))
}

function Invoke-InFramework {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ScriptText,

        [Parameter(Mandatory)]
        [string]$WorkingDirectory,

        [int]$TimeoutSeconds = 60,

        [switch]$PresetLogGlobals
    )

    $manifest = Get-FrameworkManifestPath
    $null = [System.IO.Directory]::CreateDirectory($WorkingDirectory)
    $id = [guid]::NewGuid().ToString('N')
    $childScript = [System.IO.Path]::Combine($WorkingDirectory, "inframework-$id.ps1")
    $resultFile = [System.IO.Path]::Combine($WorkingDirectory, "inframework-$id.json")

    $preset = if ($PresetLogGlobals) {
        "`$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine((Get-Location).Path, 'framework.log'); `$global:AzureArcFramework_LogLevel = 'Information'"
    } else { '' }

    $child = @"
`$ErrorActionPreference = 'Stop'
Get-ChildItem Env: | Where-Object { `$_.Name -like 'ARC_*' -or `$_.Name -like 'AZUREARC_*' } | ForEach-Object { Remove-Item -LiteralPath "Env:`$(`$_.Name)" }
`$result = [ordered]@{ Outcome = `$null; ErrorId = `$null; Message = `$null; OutputType = `$null; Output = `$null; OutputError = `$null }
`$out = @()
# Never act with the user's cached Azure login: empty the Az context for this
# process only. If that is not possible, do not run the call at all.
`$setupOk = `$true
if (Get-Module -ListAvailable -Name Az.Accounts) {
    try {
        Import-Module Az.Accounts -ErrorAction Stop
        `$null = Disable-AzContextAutosave -Scope Process
        `$null = Clear-AzContext -Scope Process -Force
    } catch {
        `$setupOk = `$false
        `$result.Outcome = 'SetupFailed'
        `$result.Message = "Could not empty the Az context: `$(`$_.Exception.Message)"
    }
}
if (`$setupOk) { try {
    Import-Module '$($manifest.Replace("'", "''"))' -Force -ErrorAction Stop
    $preset
    `$out = @(& { $ScriptText })
    `$result.Outcome = 'Returned'
} catch {
    `$result.Outcome = 'Threw'
    `$result.ErrorId = `$_.FullyQualifiedErrorId
    `$result.Message = `$_.Exception.Message
} }
# Serialise separately, so a serializer failure is not reported as the export throwing.
try {
    if (`$out.Count -gt 0 -and `$null -ne `$out[0]) {
        `$result.OutputType = `$out[0].GetType().FullName
        `$result.Output = (`$out[0] | ConvertTo-Json -Depth 2 -Compress -WarningAction SilentlyContinue)
    }
} catch {
    `$result.OutputError = `$_.Exception.Message
}
[System.IO.File]::WriteAllText('$($resultFile.Replace("'", "''"))', (ConvertTo-Json -InputObject `$result -Depth 3))
"@
    # With a BOM: Windows PowerShell 5.1 reads a script without one in the ANSI code page.
    [System.IO.File]::WriteAllText($childScript, $child, [System.Text.UTF8Encoding]::new($true))

    $exe = if ($PSVersionTable.PSEdition -eq 'Core') { [System.IO.Path]::Combine($PSHOME, 'pwsh.exe') } else { [System.IO.Path]::Combine($PSHOME, 'powershell.exe') }
    # Argument string, not ArgumentList: Windows PowerShell 5.1 (.NET Framework)
    # has no ArgumentList. The child script path is generated and has no quotes.
    $psi = New-Object System.Diagnostics.ProcessStartInfo -ArgumentList $exe
    $psi.Arguments = "-NoProfile -NonInteractive -File `"$childScript`""
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdOutTask = $proc.StandardOutput.ReadToEndAsync()
    $stdErrTask = $proc.StandardError.ReadToEndAsync()
    # A grandchild that inherited the pipes can keep them open after the child
    # exits; never wait on the streams without a bound.
    $readStream = { param($task) if ($task.Wait(5000)) { $task.Result } else { '<stream unavailable>' } }
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        # Kill($true) ends the process tree (.NET Core 3+).
        try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { $null = $_ } }
        $null = $proc.WaitForExit(5000)
        return [pscustomobject]@{ Outcome = 'Timeout'; ErrorId = $null; Message = "No result within $TimeoutSeconds s"; OutputType = $null; Output = $null; OutputError = $null; StdErr = (& $readStream $stdErrTask) }
    }

    if (-not [System.IO.File]::Exists($resultFile)) {
        return [pscustomobject]@{ Outcome = 'LaunchFailed'; ErrorId = $null; Message = "Child exited $($proc.ExitCode) without a result"; OutputType = $null; Output = (& $readStream $stdOutTask); OutputError = $null; StdErr = (& $readStream $stdErrTask) }
    }
    $r = [System.IO.File]::ReadAllText($resultFile) | ConvertFrom-Json
    [pscustomobject]@{ Outcome = $r.Outcome; ErrorId = $r.ErrorId; Message = $r.Message; OutputType = $r.OutputType; Output = $r.Output; OutputError = $r.OutputError; StdErr = (& $readStream $stdErrTask) }
}

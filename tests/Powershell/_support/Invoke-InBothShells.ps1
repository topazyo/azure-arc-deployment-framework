# tests/Powershell/_support/Invoke-InBothShells.ps1
#
# Runs one script in Windows PowerShell 5.1 and in PowerShell 7, each in its own
# child process, and returns one object per shell, 5.1 first:
#   Shell (the shell asked for: Desktop or Core), Edition and Version (both
#   reported by the child), ExitCode, TimedOut, Error, StdOut, StdErr, Result
#
# What the script writes to the pipeline is its result. It reaches the caller
# through a UTF-8 JSON file, never through the console, and Result is always an
# array. -Argument is splatted onto the script; a nested hashtable arrives there
# as a PSCustomObject. -WorkingDirectory is required, so that a command with a
# relative default path cannot write into the checkout.
#
# ExitCode is 0 when the script ended and its result was saved, and 1 when it
# threw or its result could not be written as JSON; Error then holds the message,
# and Result is empty. A script's own exit code is not passed on.
# When the child crashes, times out or saves nothing, Result is $null. The
# function throws only when a shell or the script is missing.
#   - A script that calls exit early still reports ExitCode 0, with only the
#     output it wrote before that. Rows assert on Result, not only on ExitCode.
#   - After a crash or a timeout, ExitCode is whatever the process returned, and
#     a forced kill can also give 1. Use TimedOut and Result = $null to tell
#     the cases apart.
#
# The child runs a wrapper with -File, and the wrapper runs the script with &,
# inside a try. So an error that would only end one statement ends the script.
# On 5.1, $PSScriptRoot in a param default is empty under -File and correct
# under &. A row that tests how a script behaves under -File must have its own
# script start the target with the running shell's executable and -File, and
# return that exit code as a value.
#
# PowerShell 7 turns ISO date strings into DateTime when it reads JSON and 5.1
# does not. This affects -Argument in the 7 child and Result in a 7 parent, so a
# script builds its dates itself, and returns a date as its type name and text.
# 5.1 writes a string that came from Get-Content as an object with extra fields:
# cast such text to [string], or read the file through .NET.
#
# The function works from a 5.1 parent as well as from a 7 parent.

function Invoke-InBothShells {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [hashtable]$Argument = @{},
        [int]$TimeoutSeconds = 120,
        [ValidateSet('Desktop', 'Core')][string[]]$Shell = @('Desktop', 'Core')
    )

    $script = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ScriptPath)
    if (-not [System.IO.File]::Exists($script)) { throw "Script not found: $script" }
    $folder = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($WorkingDirectory)
    $null = [System.IO.Directory]::CreateDirectory($folder)

    $executables = @{}
    foreach ($name in $Shell) {
        if ($name -eq 'Desktop') {
            $executable = [System.IO.Path]::Combine($env:SystemRoot, 'System32\WindowsPowerShell\v1.0\powershell.exe')
        }
        elseif ($PSVersionTable.PSEdition -eq 'Core') {
            $executable = [System.IO.Path]::Combine($PSHOME, 'pwsh.exe')
        }
        else {
            $found = @(Microsoft.PowerShell.Core\Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)
            $executable = if ($found.Count -gt 0) { $found[0].Source } else { 'pwsh.exe' }
        }
        if (-not [System.IO.File]::Exists($executable)) { throw "Shell not found: $executable" }
        $executables[$name] = $executable
    }

    # The only folders a 5.1 child may load modules from. An inherited PSModulePath
    # would give it the modules of PowerShell 7.
    $desktopModulePath = @(
        [System.IO.Path]::Combine([System.Environment]::GetFolderPath('MyDocuments'), 'WindowsPowerShell\Modules')
        [System.IO.Path]::Combine($env:ProgramFiles, 'WindowsPowerShell\Modules')
        [System.IO.Path]::Combine($env:windir, 'system32\WindowsPowerShell\v1.0\Modules')
    ) -join ';'

    # The wrapper's names carry a prefix because the script runs in a child scope and sees them.
    $wrapper = @'
$ibsUtf8 = New-Object System.Text.UTF8Encoding($false)
$ibsIdentity = @{ Edition = [string]$PSVersionTable.PSEdition; Version = [string]$PSVersionTable.PSVersion }
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($PSScriptRoot, 'identity.json'),
    (Microsoft.PowerShell.Utility\ConvertTo-Json -InputObject $ibsIdentity), $ibsUtf8)
$ibsOutcome = @{ Error = $null; Result = @() }
try {
    $ibsRequest = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject (
        [System.IO.File]::ReadAllText([System.IO.Path]::Combine($PSScriptRoot, 'request.json'), $ibsUtf8))
    $ibsArgument = @{}
    foreach ($ibsProperty in $ibsRequest.Argument.PSObject.Properties) { $ibsArgument[$ibsProperty.Name] = $ibsProperty.Value }
    Microsoft.PowerShell.Management\Set-Location -LiteralPath $ibsRequest.WorkingDirectory
    $ibsOutcome.Result = @(& $ibsRequest.ScriptPath @ibsArgument)
    $ibsJson = Microsoft.PowerShell.Utility\ConvertTo-Json -InputObject $ibsOutcome -Depth 8 -ErrorAction Stop
}
catch {
    $ibsOutcome = @{ Error = [string]$_.Exception.Message; Result = @() }
    $ibsJson = Microsoft.PowerShell.Utility\ConvertTo-Json -InputObject $ibsOutcome
}
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($PSScriptRoot, 'result.json'), $ibsJson, $ibsUtf8)
if ($null -ne $ibsOutcome.Error) { exit 1 }
exit 0
'@

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($name in 'Desktop', 'Core') {
        if ($Shell -notcontains $name) { continue }

        $run = [System.IO.Path]::Combine($folder, "$name-$([System.Guid]::NewGuid().ToString('N').Substring(0, 8))")
        $null = [System.IO.Directory]::CreateDirectory($run)
        $wrapperPath = [System.IO.Path]::Combine($run, 'wrapper.ps1')
        [System.IO.File]::WriteAllText($wrapperPath, $wrapper, $utf8)
        $request = @{ ScriptPath = $script; WorkingDirectory = $folder; Argument = $Argument }
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($run, 'request.json'),
            (Microsoft.PowerShell.Utility\ConvertTo-Json -InputObject $request -Depth 8), $utf8)

        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = $executables[$name]
        $policy = if ($name -eq 'Desktop') { ' -ExecutionPolicy Bypass' } else { '' }
        $start.Arguments = "-NoProfile -NonInteractive$policy -File `"$wrapperPath`""
        $start.WorkingDirectory = $folder
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        if ($name -eq 'Desktop') { $start.EnvironmentVariables['PSModulePath'] = $desktopModulePath }

        $process = [System.Diagnostics.Process]::Start($start)
        try {
            $process.StandardInput.Close()
            $stdOut = $process.StandardOutput.ReadToEndAsync()
            $stdErr = $process.StandardError.ReadToEndAsync()
            $timedOut = -not $process.WaitForExit($TimeoutSeconds * 1000)
        }
        finally {
            if (-not $process.HasExited) {
                # /T also stops what the child started. Its stderr must not end a 5.1 parent.
                $ErrorActionPreference = 'Continue'
                & ([System.IO.Path]::Combine($env:SystemRoot, 'System32\taskkill.exe')) /T /F /PID $process.Id 2>&1 | Microsoft.PowerShell.Core\Out-Null
                $null = $process.WaitForExit(10000)
            }
        }

        $identity = $null
        $outcome = $null
        $identityPath = [System.IO.Path]::Combine($run, 'identity.json')
        $resultPath = [System.IO.Path]::Combine($run, 'result.json')
        try {
            if ([System.IO.File]::Exists($identityPath)) {
                $identity = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($identityPath, $utf8))
            }
            if (-not $timedOut -and [System.IO.File]::Exists($resultPath)) {
                $outcome = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($resultPath, $utf8))
            }
        }
        catch { Microsoft.PowerShell.Utility\Write-Verbose "The $name child left a file that is not JSON: $($_.Exception.Message)" }

        [pscustomobject]@{
            Shell    = $name
            Edition  = if ($null -ne $identity) { $identity.Edition } else { $null }
            Version  = if ($null -ne $identity) { $identity.Version } else { $null }
            ExitCode = if ($process.HasExited) { $process.ExitCode } else { $null }
            TimedOut = $timedOut
            Error    = if ($null -ne $outcome) { $outcome.Error } else { $null }
            # Bounded: a process that outlives the child can keep a pipe open.
            StdOut   = if ($stdOut.Wait(10000)) { $stdOut.Result } else { '' }
            StdErr   = if ($stdErr.Wait(10000)) { $stdErr.Result } else { '' }
            Result   = if ($null -ne $outcome) { , @($outcome.Result) } else { $null }
        }
        $process.Dispose()
    }
}

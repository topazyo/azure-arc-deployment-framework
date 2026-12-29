# tests/Powershell/unit/WriteLog.Module.Tests.ps1
#
# Write-Log in module mode (AR-14). Each case runs in a fresh process that imports
# the real AzureArcFramework.psd1 under the module's StrictMode, with the framework
# log globals unset unless the case sets them (see Import-FrameworkModule.ps1).
# Entries carry a unique marker, because TEMP is shared by the whole Pester run.

BeforeAll {
    . (Join-Path $PSScriptRoot '..\_support\Import-FrameworkModule.ps1')

    function script:Invoke-WriteLogCase {
        param([string]$Name, [string]$ScriptText)
        $wd = Join-Path $TestDrive "writelog-$Name"
        $r = Invoke-InFramework -ScriptText $ScriptText -WorkingDirectory $wd -TimeoutSeconds 120
        $obj = if ($r.Outcome -eq 'Returned' -and $r.Output) { $r.Output | ConvertFrom-Json } else { $null }
        [pscustomobject]@{ Result = $r; Object = $obj }
    }
}

Describe 'Write-Log in module mode' {
    It 'runs its help example with the log globals unset and writes to the TEMP default' {
        $case = Invoke-WriteLogCase -Name 'unset' -ScriptText @'
$marker = "help-example-$([guid]::NewGuid().ToString('N'))"
Write-Log -Message $marker -Level Information -Component 'Deploy-ArcAgent' -InformationAction SilentlyContinue
$default = [System.IO.Path]::Combine($env:TEMP, 'AzureArcFramework', 'Default.log')
[pscustomobject]@{
    DefaultHasEntry = [System.IO.File]::Exists($default) -and [System.IO.File]::ReadAllText($default).Contains("[INFORMATION] [Deploy-ArcAgent] $marker")
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.DefaultHasEntry | Should -BeTrue
    }

    It 'logs a bare call (no -Level, no -LogPath) with the log globals unset at Information' {
        # The most common call form in src. $Level carries a ValidateSet, so resolving
        # an unset global into it would throw instead of logging.
        $case = Invoke-WriteLogCase -Name 'bare' -ScriptText @'
$marker = "bare-call-$([guid]::NewGuid().ToString('N'))"
Write-Log -Message $marker -InformationAction SilentlyContinue
$default = [System.IO.Path]::Combine($env:TEMP, 'AzureArcFramework', 'Default.log')
[pscustomobject]@{
    DefaultHasEntry = [System.IO.File]::Exists($default) -and [System.IO.File]::ReadAllText($default).Contains("[INFORMATION] [General] $marker")
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.DefaultHasEntry | Should -BeTrue
    }

    It 'logs at Information when the global log level is not a recognised level' {
        $case = Invoke-WriteLogCase -Name 'unknown-level' -ScriptText @'
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine((Get-Location).Path, 'global.log')
$global:AzureArcFramework_LogLevel = 'Trace'
Write-Log -Message 'entry at an unknown global level' -InformationAction SilentlyContinue
[pscustomobject]@{
    GlobalLog = if ([System.IO.File]::Exists($global:AzureArcFramework_LogPath)) { [System.IO.File]::ReadAllText($global:AzureArcFramework_LogPath) } else { '' }
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.GlobalLog | Should -Match '\[INFORMATION\] \[General\] entry at an unknown global level'
    }

    It 'writes to the global log path at the global log level when no argument is given' {
        $case = Invoke-WriteLogCase -Name 'global' -ScriptText @'
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine((Get-Location).Path, 'global.log')
$global:AzureArcFramework_LogLevel = 'Warning'
Write-Log -Message 'entry from the global settings' -WarningAction SilentlyContinue
[pscustomobject]@{
    GlobalLog = if ([System.IO.File]::Exists($global:AzureArcFramework_LogPath)) { [System.IO.File]::ReadAllText($global:AzureArcFramework_LogPath) } else { '' }
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.GlobalLog | Should -Match '\[WARNING\] \[General\] entry from the global settings'
    }

    It 'prefers an explicit -LogPath and -Level over the global settings' {
        $case = Invoke-WriteLogCase -Name 'explicit' -ScriptText @'
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine((Get-Location).Path, 'global.log')
$global:AzureArcFramework_LogLevel = 'Warning'
$explicit = [System.IO.Path]::Combine((Get-Location).Path, 'explicit.log')
Write-Log -Message 'entry with explicit settings' -LogPath $explicit -Level Debug
[pscustomobject]@{
    ExplicitLog = if ([System.IO.File]::Exists($explicit)) { [System.IO.File]::ReadAllText($explicit) } else { '' }
    GlobalLogExists = [System.IO.File]::Exists($global:AzureArcFramework_LogPath)
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.ExplicitLog | Should -Match '\[DEBUG\] \[General\] entry with explicit settings'
        $case.Object.GlobalLogExists | Should -BeFalse
    }

    It 'leaves no parameter of a dot-sourced script as a module variable' {
        # Dot-sourcing a script with a top-level param() block leaves its parameters behind, and
        # Write-Log's caller-scope fallback would then write to a leaked $LogPath default. No script
        # that the module loads has such a block, so the case adds one to a copy of the module.
        $case = Invoke-WriteLogCase -Name 'leaks' -ScriptText @'
$source = (Get-Module -Name AzureArcFramework).ModuleBase
Remove-Module -Name AzureArcFramework
$copy = Join-Path (Get-Location).Path 'src'
$null = New-Item -ItemType Directory -Path $copy
Copy-Item -LiteralPath $source -Destination $copy -Recurse
Copy-Item -LiteralPath (Join-Path $source '..\config') -Destination $copy -Recurse
Set-Content -LiteralPath (Join-Path $copy 'Powershell\AI\Planted.ps1') -Value @(
    'param([string]$LogPath = "leaked", [string]$PlantedName = "leaked")'
    '$script:PlantedRan = "$LogPath $PlantedName"'
)
Import-Module -Name (Join-Path $copy 'Powershell\AzureArcFramework.psd1')
$module = Get-Module -Name AzureArcFramework
$value = { param($Name) Get-Variable -Name $Name -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
[pscustomobject]@{
    PlantedRan = & $module $value 'PlantedRan'
    Leaked = @('LogPath', 'PlantedName' | Where-Object { & $module $value $_ }) -join ', '
}
'@
        $case.Result.Outcome | Should -Be 'Returned' -Because "$($case.Result.Message)"
        $case.Object.PlantedRan | Should -Be 'leaked leaked'
        $case.Object.Leaked | Should -Be ''
    }
}

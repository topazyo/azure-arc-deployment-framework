# tests/Powershell/unit/ModuleMode.Tests.ps1
#
# Module-mode smoke tests (AR-85): one Describe per AzureArcFramework.psd1 export,
# each calling the export through Invoke-InFramework, i.e. in a fresh process
# that imports the real manifest under the module's StrictMode, with ARC_* test
# hooks cleared, the Az context emptied and the working directory in TestDrive.
# Calls use '.invalid' server names, so nothing reaches a real host. See
# tests/Powershell/_support/Import-FrameworkModule.ps1 and ModuleModeCalls.ps1.
# The first Describe compares the call table with the manifest, and with the commands that
# the imported module offers in Windows PowerShell 5.1 and in PowerShell 7.
#
# 'unset' runs with the framework log globals unset, as in a fresh user session.
# 'preset' sets them first, to see what sits behind AR-14.
#
# Tests tagged KnownDefect pin a defect and must fail until it is fixed (the CI
# KnownDefect step enforces this). Each names the defect and the PR that fixes it
# and removes the tag, and asserts only on that defect's own message, so a
# timeout or launch failure makes the tagged test pass and turns CI red. Its
# failure message is declared as a regex in tests/Powershell/_support/known-defects.json.

BeforeAll {
    . (Join-Path $PSScriptRoot '..\_support\Import-FrameworkModule.ps1')
    . (Join-Path $PSScriptRoot '..\_support\ModuleModeCalls.ps1')
    . (Join-Path $PSScriptRoot '..\_support\Invoke-InBothShells.ps1')

    # Az.Accounts and Az.Resources without a login, for a Windows PowerShell 5.1 that lacks one of them, as on the
    # CI runner: the two calls below that look for Az modules then get as far as they do where Az is installed.
    function script:New-AzStandIn {
        $root = Join-Path $TestDrive 'az-stand-in'
        $functions = @{ 'Az.Accounts' = 'Disable-AzContextAutosave', 'Clear-AzContext', 'Get-AzContext'; 'Az.Resources' = @('Get-AzResourceGroup') }
        foreach ($module in $functions.Keys) {
            $folder = Join-Path $root $module
            $null = [System.IO.Directory]::CreateDirectory($folder)
            $text = $functions[$module] | ForEach-Object { "function $_ { param([string]`$Scope, [switch]`$Force) }" }
            [System.IO.File]::WriteAllLines((Join-Path $folder "$module.psm1"), [string[]]@($text))
            New-ModuleManifest -Path (Join-Path $folder "$module.psd1") -RootModule "$module.psm1" -FunctionsToExport $functions[$module]
        }
        $root
    }

    function script:Invoke-ExportSmoke {
        param([string]$Name, [switch]$Preset, [switch]$NeedsAz)
        $variant = if ($Preset) { 'preset' } else { 'unset' }
        $wd = Join-Path $TestDrive "mm-$Name-$variant"
        $savedModulePath = $env:PSModulePath
        try {
            if ($NeedsAz -and $PSVersionTable.PSEdition -eq 'Desktop') {
                $found = Microsoft.PowerShell.Core\Get-Module -Name Az.Accounts, Az.Resources -ListAvailable | ForEach-Object { $_.Name }
                if (@($found | Sort-Object -Unique).Count -lt 2) { $env:PSModulePath = '{0};{1}' -f (New-AzStandIn), $savedModulePath }
            }
            $r = Invoke-InFramework -ScriptText $script:ModuleModeCalls[$Name] -WorkingDirectory $wd -TimeoutSeconds 120 -PresetLogGlobals:$Preset
        }
        finally { $env:PSModulePath = $savedModulePath }
        $obj = if ($r.Outcome -eq 'Returned' -and $r.Output) { $r.Output | ConvertFrom-Json } else { $null }
        [pscustomobject]@{ Result = $r; Object = $obj; WorkingDirectory = $wd }
    }

    # The text of a non-null Error property on a returned object ('' when none).
    function script:Get-EmbeddedErrorText {
        param($Object)
        if ($null -eq $Object -or -not $Object.PSObject.Properties['Error'] -or $null -eq $Object.Error) { return '' }
        if ($Object.Error -is [string]) { return $Object.Error }
        if ($Object.Error.PSObject.Properties['Message']) { return [string]$Object.Error.Message }
        return ($Object.Error | ConvertTo-Json -Compress -Depth 2)
    }

    $script:Ar14Pattern = 'AzureArcFramework_Log(Path|Level)'
    $script:Completed = @('Returned', 'Threw')
}

Describe 'Module mode: the call table covers the manifest' {
    It 'has one smoke call per exported function' {
        $manifest = Import-PowerShellDataFile (Get-FrameworkManifestPath)
        @($script:ModuleModeCalls.Keys | Sort-Object) | Should -Be @($manifest.FunctionsToExport | Sort-Object)
    }

    It 'has one smoke call per command that the module offers in <Shell>' -ForEach @(
        @{ Shell = 'Desktop'; VersionPattern = '5.1.*' }
        @{ Shell = 'Core'; VersionPattern = '7.*' }
    ) {
        $folder = [System.IO.Path]::Combine($TestDrive, "commands-$Shell")
        $null = [System.IO.Directory]::CreateDirectory($folder)
        $probe = [System.IO.Path]::Combine($folder, 'list-commands.ps1')
        [System.IO.File]::WriteAllText($probe, @'
param([string]$ManifestPath)
Import-Module $ManifestPath -Force -ErrorAction Stop -WarningAction SilentlyContinue
Get-Command -Module AzureArcFramework -ListImported | ForEach-Object { [string]$_.Name }
'@)
        $run = Invoke-InBothShells -ScriptPath $probe -Shell $Shell -WorkingDirectory $folder -Argument @{ ManifestPath = Get-FrameworkManifestPath }
        $run.TimedOut | Should -BeFalse
        $run.Error | Should -BeNullOrEmpty
        $run.Edition | Should -Be $Shell
        $run.Version | Should -BeLike $VersionPattern
        @($run.Result | Sort-Object) | Should -Be @($script:ModuleModeCalls.Keys | Sort-Object)
    }
}

Describe 'Module mode: Initialize-ArcDeployment' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'Initialize-ArcDeployment' -NeedsAz }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'requires an Azure login before doing anything' {
        $script:S.Result.Outcome | Should -Be 'Threw'
        $script:S.Result.Message | Should -Be 'Azure login required.'
    }
}

Describe 'Module mode: New-ArcDeployment' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'New-ArcDeployment' -NeedsAz }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'returns the deployment plan for the requested server under -WhatIf' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.ServerName | Should -Be $script:ModuleModeServer
        $script:S.Object.Location | Should -Be 'eastus'
    }
}

Describe 'Module mode: Start-ArcTroubleshooter' {
    BeforeAll { $script:P = Invoke-ExportSmoke -Name 'Start-ArcTroubleshooter' -Preset }
    It 'completes in a fresh module session' { $script:P.Result.Outcome | Should -BeIn $script:Completed }
    It 'returns a report for the requested server' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.ServerName | Should -Be $script:ModuleModeServer
    }
    # AR-12 (the drift step called a Test-ConfigurationDrift the module did not load), fixed by PR-42.
    It 'does not call the unloaded Test-ConfigurationDrift' {
        Get-EmbeddedErrorText $script:P.Object | Should -Not -Match 'Test-ConfigurationDrift'
    }
}

Describe 'Module mode: Test-ArcPrerequisites' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Test-ArcPrerequisites'
        $script:P = Invoke-ExportSmoke -Name 'Test-ArcPrerequisites' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'returns a result with prerequisite checks once logging is configured' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.Success | Should -BeFalse
        @($script:P.Object.Checks).Count | Should -BeGreaterThan 0
    }
    # The call text shadows Test-NetConnection (ModuleModeCalls.ps1), so no Azure endpoint is reached.
    It 'runs its network checks without reaching Azure' {
        $network = @($script:P.Object.Checks | Where-Object { $_.Component -like 'Network-*' })
        $network.Count | Should -Be 2
        @($network | Where-Object { $_.Status -ne $false }).Count | Should -Be 0
    }
    # AR-14 (Write-Log read unset framework globals under StrictMode), fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: Deploy-ArcAgent' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'Deploy-ArcAgent' }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    # AR-07 (fixed by PR-34): the failure path must not read $backup before it is assigned.
    It 'does not fail on the unassigned $backup variable' {
        "$($script:S.Result.Message)" | Should -Not -Match '\$backup'
    }
}

Describe 'Module mode: Start-ArcDiagnostics' {
    BeforeAll { $script:P = Invoke-ExportSmoke -Name 'Start-ArcDiagnostics' -Preset }
    It 'completes in a fresh module session' { $script:P.Result.Outcome | Should -BeIn $script:Completed }
    It 'returns a diagnostics object' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.PSObject.Properties.Name | Should -Contain 'ArcStatus'
    }
    # AR-11, fixed by PR-38: the Arc section read 'Status' off an absent service under
    # StrictMode, and the whole result carried that error.
    It 'does not fail on a missing Status property' {
        Get-EmbeddedErrorText $script:P.Object | Should -Not -Match "property 'Status' cannot be found"
        $script:P.Object.PSObject.Properties.Name | Should -Not -Contain 'Error'
    }
    It 'reports the module''s placeholder log collector as NotImplemented' {
        $script:P.Object.Logs.Arc.Status | Should -BeExactly 'NotImplemented'
        $script:P.Object.Logs.Arc.Message | Should -BeExactly 'Get-ArcAgentLogs is not implemented.'
    }
}

Describe 'Module mode: Invoke-ArcAnalysis' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'Invoke-ArcAnalysis' }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'returns an analysis with a risk score for the server' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.ServerName | Should -Be $script:ModuleModeServer
        [double]$script:S.Object.RiskScore | Should -BeGreaterOrEqual 0
        [double]$script:S.Object.RiskScore | Should -BeLessOrEqual 1
    }
}

Describe 'Module mode: Start-ArcRemediation' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Start-ArcRemediation'
        $script:P = Invoke-ExportSmoke -Name 'Start-ArcRemediation' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    # AR-14, fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
    # AR-09, fixed by PR-41: the main path called Backup-AgentConfiguration, which nothing defines.
    It 'does not call the undefined Backup-AgentConfiguration' {
        "$($script:P.Result.Message)" | Should -Not -Match 'Backup-AgentConfiguration'
    }
}

Describe 'Module mode: Test-DeploymentHealth' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Test-DeploymentHealth'
        $script:P = Invoke-ExportSmoke -Name 'Test-DeploymentHealth' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'returns a health result for the server once logging is configured' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.ServerName | Should -Be $script:ModuleModeServer
    }
    # AR-14, fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
    # PR-32 (AR-05): the Arc probes fail closed instead of returning canned "Connected".
    # The StrictMode reads (AR-08, fixed by PR-35) are tested in DeploymentHealth.Module.Tests.ps1,
    # where the probes are mocked; unmocked, this call stops at the first probe.
    It 'reports that the Arc agent status probe is not implemented' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.Success | Should -BeFalse
        $script:P.Object.Error | Should -Be 'Get-ArcAgentStatus is not implemented.'
    }
}

Describe 'Module mode: Start-AIEnhancedTroubleshooting' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'Start-AIEnhancedTroubleshooting' }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'reports Skipped under -WhatIf' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.Status | Should -Be 'Skipped'
        $script:S.Object.ServerName | Should -Be $script:ModuleModeServer
    }
}

Describe 'Module mode: Invoke-AIPatternAnalysis' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Invoke-AIPatternAnalysis'
        $script:P = Invoke-ExportSmoke -Name 'Invoke-AIPatternAnalysis' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'analyses a log file once logging is configured' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        Get-EmbeddedErrorText $script:P.Object | Should -Be ''
        $script:P.Object.LogSource | Should -BeLike '*\app.log'
    }
    # No AR-14 tag here: with a readable log file this export completes with the log
    # globals unset (CI run 46216538433); AR-14 showed only on an error path.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: Get-PredictiveInsights' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Get-PredictiveInsights'
        $script:P = Invoke-ExportSmoke -Name 'Get-PredictiveInsights' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'stops with a clear error when the Python executable does not exist' {
        $script:P.Result.Outcome | Should -Be 'Threw'
        $script:P.Result.Message | Should -Be 'Python executable not found.'
    }
    # AR-14, fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: Start-AIRemediationWorkflow' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Start-AIRemediationWorkflow'
        $script:P = Invoke-ExportSmoke -Name 'Start-AIRemediationWorkflow' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    # The call passes -LogPath under the child's working directory: the workflow writes no activity log under
    # -WhatIf (its Write-ActivityLog returns early when $WhatIfPreference is set), and without -WhatIf it would write
    # there, not to C:\ProgramData.
    It 'returns a summary with zero counts for input no pattern matches' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.OverallStatus | Should -Be 'CompletedNoRemediation'
        $script:S.Object.PatternsDetected | Should -Be 0
        $script:S.Object.ActionsResolved | Should -Be 0
        $script:S.Object.ActionsExecuted | Should -Be 0
    }
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: Write-Log' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Write-Log'
        $script:P = Invoke-ExportSmoke -Name 'Write-Log' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'returns once logging is configured' {
        $script:P.Result.Outcome | Should -Be 'Returned'
    }
    # The smoke call is a bare Write-Log -Message; with the globals unset it must log,
    # not merely fail with something other than the AR-14 message.
    It 'returns with the log globals unset' {
        $script:S.Result.Outcome | Should -Be 'Returned' -Because "$($script:S.Result.Message)"
    }
    # AR-14: Write-Log ignored a set $global:AzureArcFramework_LogPath. Fixed by PR-30.
    It 'writes the entry to the configured framework log' {
        # A harness failure must not satisfy this tag; the untagged tests above report it.
        if ($script:P.Result.Outcome -notin $script:Completed) { return }
        $log = Join-Path $script:P.WorkingDirectory 'framework.log'
        [System.IO.File]::Exists($log) | Should -BeTrue
        [System.IO.File]::ReadAllText($log) | Should -Match 'module-mode smoke'
    }
    # AR-14 (the parameter defaults read unset globals under StrictMode), fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: New-RetryBlock' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'New-RetryBlock' }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'returns the script block result' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.Result | Should -Be 42
    }
}

Describe 'Module mode: Convert-ErrorToObject' {
    BeforeAll { $script:S = Invoke-ExportSmoke -Name 'Convert-ErrorToObject' }
    It 'completes in a fresh module session' { $script:S.Result.Outcome | Should -BeIn $script:Completed }
    It 'converts the error record' {
        $script:S.Result.Outcome | Should -Be 'Returned'
        $script:S.Object.Message | Should -Be 'smoke'
    }
}

Describe 'Module mode: Invoke-ErrorHandler' {
    BeforeAll {
        $script:S = Invoke-ExportSmoke -Name 'Invoke-ErrorHandler'
        $script:P = Invoke-ExportSmoke -Name 'Invoke-ErrorHandler' -Preset
    }
    It 'completes in a fresh module session' {
        $script:S.Result.Outcome | Should -BeIn $script:Completed
        $script:P.Result.Outcome | Should -BeIn $script:Completed
    }
    It 'returns the handled error once logging is configured' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.PSObject.Properties.Name | Should -Contain 'ErrorInfo'
    }
    # AR-14, fixed by PR-30.
    It 'does not fail on unset framework log globals' {
        "$($script:S.Result.Message)" | Should -Not -Match $script:Ar14Pattern
    }
}

Describe 'Module mode: Test-Connectivity' {
    BeforeAll { $script:P = Invoke-ExportSmoke -Name 'Test-Connectivity' -Preset }
    It 'completes in a fresh module session' { $script:P.Result.Outcome | Should -BeIn $script:Completed }
    It 'reports that the server name cannot be resolved' {
        $script:P.Result.Outcome | Should -Be 'Returned'
        $script:P.Object.PSObject.Properties.Name | Should -Contain 'OverallStatus'
        # Each edition's own text for an unknown host.
        $unresolved = if ($PSVersionTable.PSEdition -eq 'Core') { 'Cannot resolve the target name' } else { 'No such host is known' }
        Get-EmbeddedErrorText $script:P.Object | Should -Match $unresolved
    }
}

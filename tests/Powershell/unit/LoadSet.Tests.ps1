# tests/Powershell/unit/LoadSet.Tests.ps1
#
# Fails when neither the module import nor the remediation workflow loads a script under
# src/Powershell. A script passes when it is
#   1. dot-sourced by AzureArcFramework.psm1 (measured, see BeforeAll),
#   2. a default stage file of Start-AIRemediationWorkflow in remediation/,
#   3. under remediation/actions/, the folder of the remediation allowlist (an exception: nothing
#      loads a script from there, and it holds none today), or
#   4. on the list $StillToDelete below.

BeforeAll {
    . ([System.IO.Path]::Combine($PSScriptRoot, '..\_support\Invoke-InBothShells.ps1'))
    $script:SourceRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..\..\..\src\Powershell'))

    # Scripts that neither the import nor the workflow loads, by the card of the remediation plan
    # that deletes them. That card removes its entries. Add no file here: load it, or delete it.
    # PR-109 deletes helpers in utils/, core/ and AI/. The psm1 loads those, so they have no entry.
    $script:StillToDelete = @(
        # PR-104, the Validation folder
        'Validation/Get-ConfigurationDrifts.ps1'
        'Validation/Test-ArcAgentValidation.ps1'
        'Validation/Test-ConfigurationDrift.ps1'
        'Validation/Test-DeploymentValidation.ps1'
        'Validation/Test-ExtensionHealth.ps1'
        'Validation/Test-NetworkValidation.ps1'
        'Validation/Test-PerformanceValidation.ps1'
        'Validation/Test-ResourceProviderStatus.ps1'
        'Validation/Test-SecurityValidation.ps1'
        'Validation/ValidationMatrix.ps1'
        # PR-105, the monitoring files that the psm1 does not load
        'monitoring/Get-AMAHealthStatus.ps1'
        'monitoring/Get-AMAPerformanceMetrics.ps1'
        'monitoring/Get-ArcHealthStatus.ps1'
        'monitoring/Get-ConnectionDropHistory.ps1'
        'monitoring/Get-DataCollectionRules.ps1'
        'monitoring/Get-DiskPressureEvents.ps1'
        'monitoring/Get-EventLogErrors.ps1'
        'monitoring/Get-EventLogWarnings.ps1'
        'monitoring/Get-HighCPUEvents.ps1'
        'monitoring/Get-MemoryPressureEvents.ps1'
        'monitoring/Get-ServiceFailureHistory.ps1'
        'monitoring/Set-MonitoringRules.ps1'
        'monitoring/Test-AMAHealth.ps1'
        'monitoring/Test-DataFlow.ps1'
        'monitoring/Test-LogIngestion.ps1'
        # PR-106, the security folder
        'security/Get-SecurityAudit.ps1'
        'security/Test-SecurityCompliance.ps1'
    )

    # Paths are relative to -Root, with forward slashes.
    function Get-ScriptPath {
        param([string]$Root)
        foreach ($file in [System.IO.Directory]::GetFiles($Root, '*.ps1', 'AllDirectories')) {
            $file.Substring($Root.Length + 1).Replace('\', '/')
        }
    }

    function Get-UnloadedScript {
        param([string[]]$Script, [string[]]$Loaded, [string[]]$Stage, [string[]]$StillToDelete)
        foreach ($path in $Script) {
            if ($path -in $Loaded -or $path -in $Stage -or $path -in $StillToDelete) { continue }
            if ($path -like 'remediation/actions/*') { continue }
            $path
        }
    }

    $script:AllScripts = @(Get-ScriptPath -Root $script:SourceRoot)

    # The scripts that importing the module dot-sources. The real psd1 and psm1 are imported from a
    # copy of the folder in which each script just records its path, so the list follows the psm1
    # and none of the real scripts runs.
    $copy = [System.IO.Path]::Combine($TestDrive, 'src\Powershell')
    $null = [System.IO.Directory]::CreateDirectory($copy)
    foreach ($path in $script:AllScripts) {
        $stub = [System.IO.Path]::Combine($copy, $path)
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($stub))
        [System.IO.File]::WriteAllText($stub, "`$global:LoadSetTrace += @('$path')")
    }
    foreach ($name in 'AzureArcFramework.psd1', 'AzureArcFramework.psm1') {
        [System.IO.File]::Copy([System.IO.Path]::Combine($script:SourceRoot, $name), [System.IO.Path]::Combine($copy, $name))
    }
    $config = [System.IO.Path]::Combine($TestDrive, 'src\config')
    $null = [System.IO.Directory]::CreateDirectory($config)
    [System.IO.File]::WriteAllText([System.IO.Path]::Combine($config, 'ai_config.json'), '{}')
    $probe = [System.IO.Path]::Combine($TestDrive, 'probe.ps1')
    [System.IO.File]::WriteAllText($probe, @'
param([string]$ModuleRoot)
$global:LoadSetTrace = @()
Import-Module -Name (Join-Path $ModuleRoot 'AzureArcFramework.psd1') -WarningAction SilentlyContinue -ErrorAction Stop
$global:LoadSetTrace
'@)
    $run = Invoke-InBothShells -ScriptPath $probe -Shell Core -Argument @{ ModuleRoot = $copy } -WorkingDirectory ([System.IO.Path]::Combine($TestDrive, 'run'))
    if ($run.ExitCode -ne 0 -or $null -eq $run.Result) { throw "The import of the module copy failed: $($run.Error)" }
    $script:Loaded = @($run.Result)

    # The default paths in Start-AIRemediationWorkflow.ps1 that point into remediation/.
    $workflow = [System.Management.Automation.Language.Parser]::ParseFile(
        [System.IO.Path]::Combine($script:SourceRoot, 'AI\Start-AIRemediationWorkflow.ps1'), [ref]$null, [ref]$null)
    $script:Stages = @(
        foreach ($text in $workflow.FindAll({ $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
            if ($text.Value -like '..\remediation\*.ps1') { $text.Value.Substring(3).Replace('\', '/') }
        }
    )
}

Describe 'Load set of src/Powershell' {
    It 'every script passes one of the four rules' {
        $unloaded = @(Get-UnloadedScript -Script $script:AllScripts -Loaded $script:Loaded -Stage $script:Stages -StillToDelete $script:StillToDelete)
        $unloaded | Should -HaveCount 0
    }

    It 'the remediation workflow names these default stage files' {
        $script:Stages | Should -Be @(
            'remediation/Find-IssuePatterns.ps1'
            'remediation/Get-RemediationAction.ps1'
            'remediation/Start-RemediationAction.ps1'
            'remediation/Get-ValidationStep.ps1'
            'remediation/Test-RemediationResult.ps1'
        )
    }

    It 'each stage file and each script on the list exists' {
        $gone = @($script:Stages + $script:StillToDelete | Where-Object { $_ -notin $script:AllScripts })
        $gone | Should -HaveCount 0
    }

    It 'neither the import nor the workflow loads a script on the list' {
        $live = @($script:StillToDelete | Where-Object { $_ -in $script:Loaded -or $_ -in $script:Stages })
        $live | Should -HaveCount 0
    }

    It 'finds scripts at each depth' {
        $root = [System.IO.Path]::Combine($TestDrive, 'depth')
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::Combine($root, 'core\sub'))
        foreach ($path in 'Top.ps1', 'core\One.ps1', 'core\sub\Two.ps1') {
            [System.IO.File]::WriteAllText([System.IO.Path]::Combine($root, $path), '')
        }
        @(Get-ScriptPath -Root $root | Sort-Object) | Should -Be @('core/One.ps1', 'core/sub/Two.ps1', 'Top.ps1')
    }

    It 'reports a script that no rule covers' {
        $result = @(Get-UnloadedScript -Loaded 'utils/Loaded.ps1' -Stage 'remediation/Stage.ps1' -StillToDelete 'security/Listed.ps1' -Script @(
                'utils/Loaded.ps1', 'remediation/Stage.ps1', 'security/Listed.ps1', 'remediation/actions/Action.ps1'
                'utils/Other.ps1', 'remediation/Other.ps1', 'remediation/actions.ps1', 'security/actions/Other.ps1', 'security/Loaded.ps1'
            ))
        $result | Should -Be @('utils/Other.ps1', 'remediation/Other.ps1', 'remediation/actions.ps1', 'security/actions/Other.ps1', 'security/Loaded.ps1')
    }
}

# tests/Powershell/unit/LoadSet.Tests.ps1
#
# Fails when neither the module import nor the remediation workflow loads a script under
# src/Powershell. A script passes when it is
#   1. dot-sourced by AzureArcFramework.psm1 (measured, see BeforeAll),
#   2. a default stage file of Start-AIRemediationWorkflow in remediation/, or
#   3. under remediation/actions/, the folder of the remediation allowlist (an exception: nothing
#      loads a script from there, and it holds none today).
# Load any other script, or delete it.

BeforeAll {
    . ([System.IO.Path]::Combine($PSScriptRoot, '..\_support\Invoke-InBothShells.ps1'))
    $script:SourceRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..\..\..\src\Powershell'))

    # Paths are relative to -Root, with forward slashes.
    function Get-ScriptPath {
        param([string]$Root)
        foreach ($file in [System.IO.Directory]::GetFiles($Root, '*.ps1', 'AllDirectories')) {
            $file.Substring($Root.Length + 1).Replace('\', '/')
        }
    }

    function Get-UnloadedScript {
        param([string[]]$Script, [string[]]$Loaded, [string[]]$Stage)
        foreach ($path in $Script) {
            if ($path -in $Loaded -or $path -in $Stage) { continue }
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
    if ($run.ExitCode -ne 0 -or $null -eq $run.Result) { throw "The import of the module copy failed (exit code $($run.ExitCode), timed out: $($run.TimedOut)): $($run.Error)" }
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
    It 'every script passes one of the three rules' {
        $unloaded = @(Get-UnloadedScript -Script $script:AllScripts -Loaded $script:Loaded -Stage $script:Stages)
        $unloaded -join ', ' | Should -Be '' -Because 'each script is loaded or deleted, see the header of this file'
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

    It 'each stage file exists' {
        $gone = @($script:Stages | Where-Object { $_ -notin $script:AllScripts })
        $gone -join ', ' | Should -Be ''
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
        $result = @(Get-UnloadedScript -Loaded 'utils/Loaded.ps1' -Stage 'remediation/Stage.ps1' -Script @(
                'utils/Loaded.ps1', 'remediation/Stage.ps1', 'remediation/actions/Action.ps1'
                'utils/Other.ps1', 'remediation/Other.ps1', 'remediation/actions.ps1', 'security/actions/Other.ps1', 'security/Loaded.ps1'
            ))
        $result | Should -Be @('utils/Other.ps1', 'remediation/Other.ps1', 'remediation/actions.ps1', 'security/actions/Other.ps1', 'security/Loaded.ps1')
    }
}

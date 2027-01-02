# tests/Powershell/unit/Validation.Tests.ps1
using namespace System.Management.Automation

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

# Provide a stub Write-Log so mocks and scripts always have a target (register globally for scriptblocks).
if (-not (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)) {
    Set-Item -Path Function:global:Write-Log -Value ([scriptblock]::Create('param([string]$Message,[string]$Level="INFO",[string]$Path)'))
}

# Establish test script root and load shared logging (harmless no-op if stubbed above is replaced by mock or the real implementation).
$script:TestScriptRoot = $PSScriptRoot
if (-not $script:TestScriptRoot) { $script:TestScriptRoot = Split-Path -Parent $PSCommandPath }
if (-not $script:TestScriptRoot) { $script:TestScriptRoot = (Get-Location).Path }
Write-Host "DEBUG TestScriptRoot=$script:TestScriptRoot"
$script:WriteLogPath = Join-Path $script:TestScriptRoot '..\..\..\src\Powershell\utils\Write-Log.ps1'
if (-not (Test-Path $script:WriteLogPath)) { throw "Write-Log.ps1 not found at $script:WriteLogPath" }
. $script:WriteLogPath

# Resolve the paths up front so BeforeAll blocks can assume they exist.
$Global:GetValidationStepScriptPath = (Resolve-Path (Join-Path $script:TestScriptRoot '..\..\..\src\Powershell\remediation\Get-ValidationStep.ps1') -ErrorAction Stop).ProviderPath
$Global:ValidationRulesFixturePath = (Resolve-Path (Join-Path $script:TestScriptRoot '..\fixtures\validation_rules_sample.json') -ErrorAction Stop).ProviderPath
if (-not $Global:MockedWriteLogMessages) { $Global:MockedWriteLogMessages = [System.Collections.Generic.List[string]]::new() }

# The first Describe replaces Write-Log with a global function, which would otherwise
# shadow the real one in every test file that runs after this one. Record the global
# command table before it runs; it restores the table in AfterAll, and the last
# Describe checks that the table is as this file found it.
BeforeAll {
    $script:OverriddenCommandNames = @('Write-Log')
    # Code in a module resolves commands through the module and global scopes only, so
    # this sees the global table a later test file sees, not this file's script scope.
    $script:GlobalView = New-Module -ScriptBlock { } -Function @()

    function Get-GlobalFunctionTable {
        # Name -> script block of every global function in this session. The Function:
        # drive lists session state only; Get-Command would also list (and by exact
        # name may import) commands of modules that are installed but not loaded.
        $table = @{}
        foreach ($fn in (& $script:GlobalView { Microsoft.PowerShell.Management\Get-ChildItem -Path Function:\ })) {
            $table[$fn.Name] = $fn.ScriptBlock
        }
        return $table
    }

    function Restore-GlobalFunctionState {
        # Scope-qualified Remove-Item (Function:global:X) silently removes nothing, so
        # remove the nearest visible definition until none is left in session state,
        # then put back the global definition recorded before the first Describe.
        # Every name is restored before any failure is reported, so one stuck name
        # cannot leave the others stubbed.
        if ($null -eq $script:GlobalFunctionsAtStart) {
            throw 'The global function table was not recorded; the file-level BeforeAll failed.'
        }
        $failures = [System.Collections.Generic.List[string]]::new()
        foreach ($name in $script:OverriddenCommandNames) {
            $removed = 0
            while ((Microsoft.PowerShell.Management\Test-Path -LiteralPath "Function:\$name") -and $removed -lt 10) {
                Microsoft.PowerShell.Management\Remove-Item -LiteralPath "Function:\$name"
                $removed++
            }
            if (Microsoft.PowerShell.Management\Test-Path -LiteralPath "Function:\$name") {
                $failures.Add($name)
                continue
            }
            if ($script:GlobalFunctionsAtStart.ContainsKey($name)) {
                Microsoft.PowerShell.Management\Set-Item -Path "Function:global:$name" -Value $script:GlobalFunctionsAtStart[$name]
            }
        }
        if ($failures.Count -gt 0) {
            throw "Could not remove the function overrides of: $($failures -join ', ')."
        }
    }

    $script:GlobalFunctionsAtStart = Get-GlobalFunctionTable
}

Describe 'Get-ValidationStep.ps1 Tests' {
    BeforeAll {
        $script:ScriptPathGetValidation = $Global:GetValidationStepScriptPath
        . $script:ScriptPathGetValidation
    }

    # BeforeEach below replaces Write-Log with a global function.
    AfterAll { Restore-GlobalFunctionState }

    BeforeEach {
        $Global:MockedWriteLogMessages.Clear()
        Set-Item Function:global:Write-Log -Value { param([string]$Message,[string]$Level="INFO",[string]$Path) $Global:MockedWriteLogMessages.Add("VAL_STEP_LOG: [$Level] $Message") }
    }

    It 'uses rule replacement when MergeBehavior is Replace' {
        $action = [pscustomobject]@{
            RemediationActionId = 'REM_RULE_ONLY'
            Title = 'Rule only'
            SuccessCriteria = "service 'Ignored' should be 'Running'"
        }

        $result = Get-ValidationStep -RemediationAction $action -ValidationRulesPath $Global:ValidationRulesFixturePath

        @($result).Count | Should -Be 1
        $result[0].ValidationStepId | Should -Be 'VR_Simple'
        $result[0].ValidationType | Should -Be 'ScriptExecutionCheck'
    }

    It 'appends derived step when MergeBehavior is AppendDerived' {
        $action = [pscustomobject]@{
            RemediationActionId = 'REM_APPEND'
            Title = 'Append derived'
            SuccessCriteria = "service 'ArcSvc' should be 'Running'"
            ResolvedParameters = @{ ServiceName = 'ArcSvc' }
        }

        $result = Get-ValidationStep -RemediationAction $action -ValidationRulesPath $Global:ValidationRulesFixturePath

        $result.Count | Should -Be 2
        ($result | Where-Object { $_.ValidationStepId -eq 'VR_Base' }).ValidationType | Should -Be 'ManualCheck'
        @($result | Where-Object { $_.ValidationType -eq 'ServiceStateCheck' }).Count | Should -BeGreaterThan 0
    }

    It 'defaults to ManualCheck when SuccessCriteria is empty and no rules apply' {
        $action = [pscustomobject]@{
            RemediationActionId = 'REM_EMPTY'
            Title = 'No criteria'
            SuccessCriteria = ''
            ResolvedParameters = @{}
        }

        $result = Get-ValidationStep -RemediationAction $action
        @($result).Count | Should -Be 1
        $result[0].ValidationType | Should -Be 'ManualCheck'
    }

    It 'warns and falls back when validation rules file is missing' {
        $action = [pscustomobject]@{
            RemediationActionId = 'REM_MISSING_RULES'
            Title = 'Missing rules'
            SuccessCriteria = ''
            ResolvedParameters = @{}
        }

        $missingPath = Join-Path $TestDrive 'missing_rules.json'
        $result = Get-ValidationStep -RemediationAction $action -ValidationRulesPath $missingPath

        @($result).Count | Should -Be 1
        $result[0].ValidationType | Should -Be 'ManualCheck'
    }
}

# Runs after every Describe above (declaration order). Compares every global function,
# not only the names this file is known to override, so a new override without a
# restore fails here instead of in whichever test file happens to run next.
Describe 'Validation.Tests.ps1 leaves the global command table as it found it' {
    It 'has the same global functions, with the same definitions, as before its first Describe' {
        $now = Get-GlobalFunctionTable
        $names = @(@($script:GlobalFunctionsAtStart.Keys) + @($now.Keys) | Sort-Object -Unique)
        $changed = foreach ($name in $names) {
            $before = $script:GlobalFunctionsAtStart[$name]
            $after = $now[$name]
            if (($null -eq $before) -ne ($null -eq $after) -or "$before" -ne "$after") { $name }
        }
        @($changed) -join ', ' | Should -Be ''
    }
}

# tests/Powershell/unit/Remediation.Tests.ps1
using namespace System.Management.Automation

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

$script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }

Describe 'Start-RemediationAction.ps1' {
    BeforeAll {
        if (-not $script:TestScriptRootSafe) {
            $script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }
        }
        $script:ScriptPath_StartRemediation = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\..\..\src\Powershell\remediation\Start-RemediationAction.ps1'))
        . $script:ScriptPath_StartRemediation
    }


    It 'skips execution when -WhatIf is used' {
        $approvedAction = [PSCustomObject]@{
            RemediationActionId = 'REM_Skip'
            Title = 'Skip run'
            ImplementationType = 'Manual'
            Description = 'Manual action not executed under WhatIf.'
            ResolvedParameters = @{}
        }

        $result = Start-RemediationAction -ApprovedAction $approvedAction -LogPath (Join-Path $TestDrive 'start-remediation-skip.log') -WhatIf

        $result.Status | Should -Be 'SkippedWhatIf'
        $result.Output | Should -Match 'Execution skipped'
    }

    It 'refuses a function action without running it (PR-49)' {
        function Invoke-RemediationProbe {
            param([string]$Name)
            return "Hello $Name"
        }

        $approvedAction = [PSCustomObject]@{
            RemediationActionId = 'REM_Function'
            Title = 'Call function'
            ImplementationType = 'Function'
            TargetFunction = 'Invoke-RemediationProbe'
            ResolvedParameters = @{ Name = 'Arc' }
        }

        $result = Start-RemediationAction -ApprovedAction $approvedAction -LogPath (Join-Path $TestDrive 'start-remediation-func.log')

        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'FunctionDisabled'
        $result.Output | Should -Not -Match 'Hello Arc'
    }

    It 'runs the backup for the caller''s items when backup is enabled' {
        $backupScript = Join-Path $TestDrive 'Backup-OperationState.ps1'
        @'
function Backup-OperationState {
    [CmdletBinding()]
    param([string]$OperationId, [string]$BackupPathBase, [object[]]$ItemsToBackup, [string]$LogPath, [switch]$Compress, [switch]$KeepUncompressed)
    Set-Content -LiteralPath (Join-Path $BackupPathBase 'backup.marker') -Value "$OperationId;$(@($ItemsToBackup).Count)"
    [PSCustomObject]@{ Status = 'Success' }
}
'@ | Set-Content -Path $backupScript -Encoding ASCII

        $approvedAction = [PSCustomObject]@{
            RemediationActionId = 'REM_Backup'
            Title = 'Manual with backup'
            ImplementationType = 'Manual'
            Description = 'Backup before manual step'
            ResolvedParameters = @{}
        }

        $backupTarget = Join-Path $TestDrive 'backup-target'
        $items = @(@{ Type = 'File'; Path = $backupScript })
        $result = Start-RemediationAction -ApprovedAction $approvedAction -BackupStateBeforeExecution:$true -BackupItems $items -BackupScriptPath $backupScript -BackupPath $backupTarget -LogPath (Join-Path $TestDrive 'start-remediation-backup.log')

        $result.Status | Should -Be 'ManualActionRequired'
        $result.BackupPerformed | Should -BeTrue
        $result.BackupSuccessful | Should -BeTrue
        $result.BackupPathUsed | Should -Be $backupTarget
        Get-Content -LiteralPath (Join-Path $backupTarget 'backup.marker') | Should -Be 'Before_REM_Backup;1'
    }

    It 'passes compress flags to the backup function' {
        $backupScript = Join-Path $TestDrive 'Backup-OperationState.ps1'
        @'
function Backup-OperationState {
    [CmdletBinding()]
    param([string]$OperationId, [string]$BackupPathBase, [object[]]$ItemsToBackup, [string]$LogPath, [switch]$Compress, [switch]$KeepUncompressed)
    Set-Content -LiteralPath (Join-Path $BackupPathBase 'flags.txt') -Value "Compress=$Compress;Keep=$KeepUncompressed"
    [PSCustomObject]@{ Status = 'Success' }
}
'@ | Set-Content -Path $backupScript -Encoding ASCII

        $approvedAction = [PSCustomObject]@{
            RemediationActionId = 'REM_BackupFlags'
            Title = 'Manual with compressed backup'
            ImplementationType = 'Manual'
            Description = 'Backup with flags'
            ResolvedParameters = @{}
        }

        $backupTarget = Join-Path $TestDrive 'backup-flags'
        $items = @(@{ Type = 'File'; Path = $backupScript })
        $result = Start-RemediationAction -ApprovedAction $approvedAction -BackupStateBeforeExecution:$true -BackupItems $items -BackupScriptPath $backupScript -BackupPath $backupTarget -BackupCompress -BackupKeepUncompressed -LogPath (Join-Path $TestDrive 'start-remediation-backupflags.log')

        $result.BackupPerformed | Should -BeTrue
        $result.BackupCompressRequested | Should -BeTrue
        $result.BackupKeepUncompressedRequested | Should -BeTrue
        Get-Content -LiteralPath (Join-Path $backupTarget 'flags.txt') | Should -Be 'Compress=True;Keep=True'
    }

    It 'refuses an executable that is not on the allowlist (PR-49)' {
        $exePath = Join-Path $TestDrive 'fail.cmd'
        "@echo off`nexit 5" | Set-Content -Path $exePath -Encoding ASCII

        $approvedAction = [PSCustomObject]@{
            RemediationActionId = 'REM_ExeFail'
            Title = 'Failing exe'
            ImplementationType = 'Executable'
            TargetScriptPath = $exePath
            ResolvedParameters = @{}
        }

        $result = Start-RemediationAction -ApprovedAction $approvedAction -LogPath (Join-Path $TestDrive 'start-remediation-exe.log')

        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'ExecutableNotAllowlisted'
        $result.ExitCode | Should -BeNullOrEmpty
    }
}

Describe 'Test-RemediationResult.ps1' {
    BeforeAll {
        if (-not $script:TestScriptRootSafe) {
            $script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }
        }
        $script:ScriptPath_TestRemediation = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\..\..\src\Powershell\remediation\Test-RemediationResult.ps1'))
        . $script:ScriptPath_TestRemediation
    }


    It 'refuses a function validation step without calling it (PR-49)' {
        $script:ValidationProbeCalls = 0
        function Invoke-ValidationProbe {
            param([bool]$Flag)
            $script:ValidationProbeCalls++
            return $Flag
        }

        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VAL_FUNC_OK'
                ValidationType = 'FunctionCall'
                ValidationTarget = 'Invoke-ValidationProbe'
                ExpectedResult = '$true'
                Parameters = @{ Flag = $true }
                Description = 'Function returns true when Flag is true'
            }
        )

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath (Join-Path $TestDrive 'test-remediation-success.log')

        $result.OverallValidationStatus | Should -Be 'Failed'
        $result.ValidationStepResults[0].Status | Should -Be 'Failed'
        $result.ValidationStepResults[0].ActualResult | Should -Be 'RefusedByPolicy'
        $script:ValidationProbeCalls | Should -Be 0
    }

    It 'refuses a script validation step (PR-49)' {
        $missingScriptPath = Join-Path $TestDrive 'missing-validation.ps1'
        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VAL_SCRIPT_MISSING'
                ValidationType = 'ScriptExecutionCheck'
                ValidationTarget = $missingScriptPath
                ExpectedResult = '$true'
                Parameters = @{}
                Description = 'Missing validation script should fail'
            }
        )

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath (Join-Path $TestDrive 'test-remediation-missing.log')

        $result.OverallValidationStatus | Should -Be 'Failed'
        $result.ValidationStepResults[0].Status | Should -Be 'Failed'
        $result.ValidationStepResults[0].ActualResult | Should -Be 'RefusedByPolicy'
    }

    It 'marks manual checks as requiring confirmation' {
        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VAL_MANUAL'
                ValidationType = 'ManualCheck'
                ValidationTarget = 'Manual review'
                ExpectedResult = ''
                Parameters = @{}
                Description = 'Operator must confirm'
            }
        )

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath (Join-Path $TestDrive 'test-remediation-manual.log')

        $result.OverallValidationStatus | Should -Be 'RequiresManualActionOrNotImplemented'
        $result.ValidationStepResults[0].Status | Should -Be 'RequiresManualConfirmation'
        $result.ValidationStepResults[0].ActualResult | Should -Be 'PendingOperatorConfirmation'
    }

    It 'marks unknown validation types as not implemented' {
        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VAL_UNKNOWN'
                ValidationType = 'UnknownType'
                ValidationTarget = 'n/a'
                ExpectedResult = ''
                Parameters = @{}
                Description = 'Unknown validation type'
            }
        )

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath (Join-Path $TestDrive 'test-remediation-unknown.log')

        $result.OverallValidationStatus | Should -Be 'RequiresManualActionOrNotImplemented'
        $result.ValidationStepResults[0].Status | Should -Be 'NotImplemented'
        $result.ValidationStepResults[0].ActualResult | Should -Be 'UnsupportedValidationType'
    }

    It 'flags a check that throws as an execution error' {
        Mock Get-Service { throw [System.InvalidOperationException]::new('boom') }

        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VAL_FUNC_FAIL'
                ValidationType = 'ServiceStateCheck'
                ValidationTarget = 'himds'
                ExpectedResult = 'Running'
                Parameters = @{}
                Description = 'Service query throws'
            }
        )

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath (Join-Path $TestDrive 'test-remediation-func-fail.log')
        Should -Invoke Get-Service -Times 1 -Exactly

        $result.OverallValidationStatus | Should -Be 'Failed'
        $result.ValidationStepResults[0].Status | Should -Be 'FailedExecutionError'
        $result.ValidationStepResults[0].ActualResult | Should -Be 'ExecutionError'
        $result.ValidationStepResults[0].Notes | Should -Match 'boom'
    }
}

Describe 'Start-AIRemediationWorkflow.ps1' {
    BeforeAll {
        if (-not $script:TestScriptRootSafe) {
            $script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }
        }
        $script:ScriptPath_Workflow = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\..\..\src\Powershell\AI\Start-AIRemediationWorkflow.ps1'))
        . $script:ScriptPath_Workflow

        # Stage doubles define the stage's function and nothing else (the workflow loads only such files, PR-50). They
        # live in TestDrive so a run never writes into the tracked tests/ tree, and read the data New-WorkflowRecommendations
        # sets in script scope (a plain read, resolved through the caller's scopes).
        $script:StageDir = Join-Path $TestDrive 'stages'
        New-Item -ItemType Directory -Path $script:StageDir -Force | Out-Null
        $script:ConvertDouble = Join-Path $script:StageDir 'ConvertTo-AIFeatures.ps1'
        Set-Content -LiteralPath $script:ConvertDouble -Encoding ASCII -Value @'
function ConvertTo-AIFeatures {
    param([object[]]$InputData, [string]$LogPath)
    $WorkflowStubFeatures
}
'@
        $script:RecoDouble = Join-Path $script:StageDir 'Get-AIRecommendations.ps1'
        Set-Content -LiteralPath $script:RecoDouble -Encoding ASCII -Value @'
function Get-AIRecommendations {
    param([object[]]$InputFeatures, [string]$RecommendationRulesPath, [string]$LogPath)
    $WorkflowStubRecommendations
}
'@
        $script:StartDouble = Join-Path $script:StageDir 'Start-RemediationAction.ps1'
        Set-Content -LiteralPath $script:StartDouble -Encoding ASCII -Value @'
function Start-RemediationAction {
    param([pscustomobject]$ApprovedAction, [string]$LogPath)
    if ($ApprovedAction.RemediationActionId -eq 'REM_REC_FAIL') {
        return [pscustomobject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Failed'; Output = ''; Errors = 'boom' }
    }
    [pscustomobject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Success'; Output = 'ok'; Errors = '' }
}
'@
        $script:GetValidationDouble = Join-Path $script:StageDir 'Get-ValidationStep.ps1'
        Set-Content -LiteralPath $script:GetValidationDouble -Encoding ASCII -Value @'
function Get-ValidationStep {
    param([pscustomobject]$RemediationAction, [string]$ValidationRulesPath, [string]$LogPath)
    @([pscustomobject]@{ ValidationStepId = 'VAL_RULE'; RemediationActionId = $RemediationAction.RemediationActionId; Description = 'rule step'; ValidationType = 'ManualCheck'; ValidationTarget = 'Operator'; ExpectedResult = 'Confirmed'; ActualResult = $null; Status = 'NotRun'; Parameters = $null })
}
'@
        $script:TestValidationDouble = Join-Path $script:StageDir 'Test-RemediationResult.ps1'
        Set-Content -LiteralPath $script:TestValidationDouble -Encoding ASCII -Value @'
function Test-RemediationResult {
    param([object[]]$ValidationSteps, [pscustomobject]$RemediationActionResult, [string]$LogPath)
    [pscustomobject]@{ OverallValidationStatus = 'Failed'; ValidationStepResults = $ValidationSteps }
}
'@
        # A validation stage that passes: the workflow runs an action only when its validation stages load (AGENTS gate 9).
        $script:PassValidationDouble = Join-Path $script:StageDir 'pass\Test-RemediationResult.ps1'
        New-Item -ItemType Directory -Path (Split-Path $script:PassValidationDouble) -Force | Out-Null
        Set-Content -LiteralPath $script:PassValidationDouble -Encoding ASCII -Value @'
function Test-RemediationResult {
    param([object[]]$ValidationSteps, [pscustomobject]$RemediationActionResult, [string]$LogPath)
    [pscustomobject]@{ OverallValidationStatus = 'Passed'; ValidationStepResults = $ValidationSteps }
}
'@

        function script:New-WorkflowRecommendations {
            param([string[]]$Ids)
            $features = @([PSCustomObject]@{ FeatureA = 1 })
            $script:WorkflowStubFeatures = $features
            $script:WorkflowStubRecommendations = @(
                [PSCustomObject]@{
                    InputItem = $features[0]
                    Recommendations = @(foreach ($id in $Ids) {
                        [PSCustomObject]@{ RecommendationId = $id; Title = "$id action"; Description = 'desc'; Severity = 'High'; Confidence = 0.9 }
                    })
                }
            )
        }
    }

    It 'runs automatic remediation flow with mocks and returns summary' {
        New-WorkflowRecommendations -Ids 'REC_SVC001'
        $input = @([PSCustomObject]@{ Name = 'srv1'; Message = 'Service terminated unexpectedly' })
        $result = Start-AIRemediationWorkflow -InputData $input -RemediationMode 'Automatic' -LogPath (Join-Path $TestDrive 'workflow.log') -ConvertToAIFeaturesPath $script:ConvertDouble -GetAIRecommendationsPath $script:RecoDouble -StartRemediationActionPath $script:StartDouble -GetValidationStepPath $script:GetValidationDouble -TestRemediationResultPath $script:PassValidationDouble

        $result.OverallStatus | Should -Be 'Completed'
        $result.InputItemCount | Should -Be 1
        $result.FeaturesGeneratedCount | Should -Be 1
        $result.RecommendationsOutputCount | Should -Be 1
        $result.RemediationResults.Count | Should -Be 1
        $result.RemediationResults[0].Status | Should -Be 'Success'
    }

    It 'surfaces remediation failures in overall status' {
        New-WorkflowRecommendations -Ids 'REC_OK', 'REC_FAIL'
        $input = @([PSCustomObject]@{ Name = 'srv1'; Message = 'Service terminated unexpectedly' })
        $result = Start-AIRemediationWorkflow -InputData $input -RemediationMode 'Automatic' -LogPath (Join-Path $TestDrive 'workflow-fail.log') -ConvertToAIFeaturesPath $script:ConvertDouble -GetAIRecommendationsPath $script:RecoDouble -StartRemediationActionPath $script:StartDouble -GetValidationStepPath $script:GetValidationDouble -TestRemediationResultPath $script:PassValidationDouble

        $result.OverallStatus | Should -Be 'CompletedWithFailures'
        $result.RemediationResults.Count | Should -Be 2
    }

    It 'runs validation when rules are provided' {
        New-WorkflowRecommendations -Ids 'REC_VAL'
        # The workflow stops when a rule file it is given cannot be used (PR-141).
        Set-Content -LiteralPath (Join-Path $TestDrive 'rules.json') -Encoding ASCII -Value '{ "validationRules": [ { "AppliesToRemediationActionId": "REM_NONE" } ] }'
        $input = @([PSCustomObject]@{ Name = 'srv1'; Message = 'Service terminated unexpectedly' })
        $result = Start-AIRemediationWorkflow -InputData $input -RemediationMode 'Automatic' -LogPath (Join-Path $TestDrive 'workflow-validate.log') -ConvertToAIFeaturesPath $script:ConvertDouble -GetAIRecommendationsPath $script:RecoDouble -StartRemediationActionPath $script:StartDouble -GetValidationStepPath $script:GetValidationDouble -TestRemediationResultPath $script:TestValidationDouble -ValidationRulesPath (Join-Path $TestDrive 'rules.json')

        $result.OverallStatus | Should -Be 'CompletedWithValidationFailures'
        $result.RemediationResults.Count | Should -Be 1
        $result.ValidationReports.Count | Should -Be 1
        $result.ValidationReports[0].OverallValidationStatus | Should -Be 'Failed'
        # The report must come from the Test-RemediationResult stub, not from the
        # workflow's "no reports produced" fallback, which has no step results.
        $result.ValidationReports[0].ValidationStepResults[0].ValidationStepId | Should -Be 'VAL_RULE'
    }
}

Describe 'Find-IssuePatterns.ps1' {
    BeforeAll {
        if (-not $script:TestScriptRootSafe) {
            $script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }
        }
        $script:ScriptPath_FindIssuePatterns = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\..\..\src\Powershell\remediation\Find-IssuePatterns.ps1'))
        . $script:ScriptPath_FindIssuePatterns
    }

    It 'loads patterns from JSON and matches items' {
        $patternsPath = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\fixtures\issue_patterns_sample.json'))

        $input = @(
            [PSCustomObject]@{ Message = 'json-hit present'; Source = 'app' },
            [PSCustomObject]@{ CpuPercentage = 92; DurationSeconds = 180; Source = 'perf' },
            [PSCustomObject]@{ Message = 'prefix:disconnected agent'; Source = 'AzureConnectedMachineAgent' }
        )

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath $patternsPath -LogPath (Join-Path $TestDrive 'find-issue-patterns-json.log')

        $result.Count | Should -Be 3
        @($result | Where-Object { $_.MatchedIssueId -eq 'JSONDetected' }).Count | Should -Be 1
        @($result | Where-Object { $_.MatchedIssueId -eq 'CPUSustainedHighJson' }).Count | Should -Be 1
        @($result | Where-Object { $_.MatchedIssueId -eq 'AgentPrefixDown' }).Count | Should -Be 1

        $cpuMatch = $result | Where-Object { $_.MatchedIssueId -eq 'CPUSustainedHighJson' } | Select-Object -First 1
        $cpuMatch.SuggestedRemediationId | Should -Be 'REM_JSON_CPUCapture'
    }

    It 'evaluates diagnostics sample and hits builtin patterns' {
        $diagnosticsPath = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\fixtures\diagnostics_pattern_sample.json'))
        $diagnosticItems = Get-Content -Path $diagnosticsPath -Raw | ConvertFrom-Json

        $findError = $null
        try {
            $result = Find-IssuePatterns -InputData $diagnosticItems -LogPath (Join-Path $TestDrive 'find-issue-patterns-diagnostics.log') -ErrorAction Stop
        } catch {
            $findError = $_
        }

        $findError | Should -BeNullOrEmpty

        $result.Count | Should -BeGreaterOrEqual 4
        @($result | Where-Object { $_.MatchedIssueId -eq 'ArcAgentDisconnected' }).Count | Should -Be 1
        @($result | Where-Object { $_.MatchedIssueId -eq 'ExtensionInstallFailure' }).Count | Should -Be 1
        @($result | Where-Object { $_.MatchedIssueId -eq 'CPUSustainedHigh' }).Count | Should -Be 1
        @($result | Where-Object { $_.MatchedIssueId -eq 'PolicyAssignmentNonCompliant' }).Count | Should -Be 1
    }
}

Describe 'Get-RemediationAction.ps1' {
    BeforeAll {
        if (-not $script:TestScriptRootSafe) {
            $script:TestScriptRootSafe = if ($PSCommandPath) { Split-Path $PSCommandPath -Parent } elseif ($MyInvocation.MyCommand.Path) { Split-Path $MyInvocation.MyCommand.Path -Parent } else { (Get-Location).Path }
        }
        $script:ScriptPath_GetRemediationAction = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\..\..\src\Powershell\remediation\Get-RemediationAction.ps1'))
        . $script:ScriptPath_GetRemediationAction
    }

    It 'loads remediation rules from JSON and resolves parameters' {
        $rulesPath = [System.IO.Path]::GetFullPath((Join-Path $script:TestScriptRootSafe '..\fixtures\remediation_rules_sample.json'))

        $matchedIssues = @(
            [PSCustomObject]@{
                MatchedIssueId = 'JSONDetected'
                MatchedIssueDescription = 'json match'
                MatchedItem = [PSCustomObject]@{ Message = 'json-hit present'; Source = 'app' }
                PatternSeverity = 'High'
                SuggestedRemediationId = 'REM_JSON_Action'
            },
            [PSCustomObject]@{
                MatchedIssueId = 'CPUSustainedHighJson'
                MatchedIssueDescription = 'cpu high'
                MatchedItem = [PSCustomObject]@{ CpuPercentage = 92; DurationSeconds = 180; Source = 'perf' }
                PatternSeverity = 'Medium'
                SuggestedRemediationId = 'REM_JSON_CPUCapture'
            }
        )

        $issueIdOnly = [PSCustomObject]@{
            IssueId = 'AgentPrefixDown'
            Message = 'prefix:disconnected agent'
            Source = 'AzureConnectedMachineAgent'
        }

        $input = @($matchedIssues[0], $matchedIssues[1], $issueIdOnly)

        $result = Get-RemediationAction -InputObject $input -RemediationRulesPath $rulesPath -MaxActionsPerInput 1 -LogPath (Join-Path $TestDrive 'get-remediation-action-json.log')

        $result.Count | Should -Be 3

        $jsonAction = $result | Where-Object { $_.InputContext.MatchedIssueId -eq 'JSONDetected' } | Select-Object -First 1
        $jsonAction.SuggestedActions.Count | Should -Be 1
        $jsonAction.SuggestedActions[0].RemediationActionId | Should -Be 'REM_JSON_Action'
        $jsonAction.SuggestedActions[0].ResolvedParameters.MessageSnippet | Should -Be 'json-hit present'

        $cpuAction = $result | Where-Object { $_.InputContext.MatchedIssueId -eq 'CPUSustainedHighJson' } | Select-Object -First 1
        $cpuAction.SuggestedActions[0].RemediationActionId | Should -Be 'REM_JSON_CPUCapture'
        $cpuAction.SuggestedActions[0].ResolvedParameters.SampleSeconds | Should -Be 180

        $agentAction = $result | Where-Object { $_.InputContext.IssueId -eq 'AgentPrefixDown' } | Select-Object -First 1
        $agentAction.SuggestedActions[0].RemediationActionId | Should -Be 'REM_JSON_RestartAgent'
        $agentAction.SuggestedActions[0].ResolvedParameters.ServiceSource | Should -Be 'AzureConnectedMachineAgent'
    }
}

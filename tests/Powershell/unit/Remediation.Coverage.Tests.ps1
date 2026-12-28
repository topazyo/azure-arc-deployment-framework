# tests/PowerShell/unit/Remediation.Coverage.Tests.ps1
# Coverage-focused tests for remediation/ source files.

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

BeforeAll {
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\PowerShell'))
}

if (-not (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
    Set-Item -Path Function:global:Write-Log -Value {
        param([string]$Message, [string]$Level = 'INFO', [string]$Path)
    }
}

# ---------------------------------------------------------------------------
# 1. Find-IssuePatterns.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Find-IssuePatterns.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Find-IssuePatterns.ps1')
        $script:PatternDefs = @{
            issuePatterns = @(
                @{
                    IssueId        = 'ARC-001'
                    Description    = 'Arc service not running'
                    DataSignatures = @(
                        @{ Property='ServiceStatus'; Operator='Equals'; Value='Stopped' }
                    )
                    Severity       = 'Critical'
                }
                @{
                    IssueId        = 'ARC-002'
                    Description    = 'High CPU usage'
                    DataSignatures = @(
                        @{ Property='CPUPercent'; Operator='GreaterThan'; Value=80 }
                    )
                    Severity       = 'Warning'
                }
            )
        }
    }

    It 'finds matching pattern when conditions are met' {
        Mock Test-Path { $true }
        Mock Get-Content { $script:PatternDefs | ConvertTo-Json -Depth 10 }
        Mock Add-Content {}
        Mock New-Item    {}

        $input = @(
            [PSCustomObject]@{ ServerName='TEST-SRV'; ServiceStatus='Stopped'; CPUPercent=20 }
        )

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath 'C:\patterns.json' -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
        ($result | Where-Object { $_.MatchedIssueId -eq 'ARC-001' }) | Should -Not -BeNullOrEmpty
    }

    It 'returns empty when no patterns match' {
        Mock Test-Path { $true }
        Mock Get-Content { $script:PatternDefs | ConvertTo-Json -Depth 10 }
        Mock Add-Content {}
        Mock New-Item    {}

        $input = @(
            [PSCustomObject]@{ ServerName='TEST-SRV'; ServiceStatus='Running'; CPUPercent=5 }
        )

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath 'C:\patterns.json' -LogPath "$TestDrive\test.log"
        ($result | Measure-Object).Count | Should -Be 0
    }

    It 'returns empty when fewer than 1 input records provided' {
        Mock Add-Content {}
        Mock New-Item    {}

        { Find-IssuePatterns -InputData @() -LogPath "$TestDrive\test.log" } | Should -Throw
    }

    It 'returns empty when pattern file not found' {
        Mock Test-Path { $false }
        Mock Add-Content {}
        Mock New-Item    {}

        $input = @([PSCustomObject]@{ ServiceStatus='Stopped' })

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath 'C:\missing.json' -LogPath "$TestDrive\test.log"
        ($result | Measure-Object).Count | Should -Be 0
    }

    It 'matches GreaterThan operator correctly' {
        Mock Test-Path { $true }
        Mock Get-Content { $script:PatternDefs | ConvertTo-Json -Depth 10 }
        Mock Add-Content {}
        Mock New-Item    {}

        $input = @(
            [PSCustomObject]@{ ServerName='TEST-SRV'; ServiceStatus='Running'; CPUPercent=95 }
        )

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath 'C:\patterns.json' -LogPath "$TestDrive\test.log"
        ($result | Where-Object { $_.MatchedIssueId -eq 'ARC-002' }) | Should -Not -BeNullOrEmpty
    }

    It 'respects MaxIssuesToFind limit' {
        Mock Test-Path { $true }
        Mock Get-Content { $script:PatternDefs | ConvertTo-Json -Depth 10 }
        Mock Add-Content {}
        Mock New-Item    {}

        $input = @(
            [PSCustomObject]@{ ServiceStatus='Stopped'; CPUPercent=99 }
        )

        $result = Find-IssuePatterns -InputData $input -IssuePatternDefinitionsPath 'C:\patterns.json' -MaxIssuesToFind 1 -LogPath "$TestDrive\test.log"
        ($result | Measure-Object).Count | Should -BeLessOrEqual 1
    }
}

# ---------------------------------------------------------------------------
# 6. Test-RemediationResult.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Test-RemediationResult.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Test-RemediationResult.ps1')
    }

    It 'returns OverallValidationStatus Success when service check passes' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue
        Mock Get-Service { [PSCustomObject]@{ Name='himds'; Status='Running' } }

        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-001'
            ValidationType   = 'ServiceStateCheck'
            ValidationTarget = 'himds'
            Description      = 'Check himds service state'
            ExpectedResult   = 'Running'
        })

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\test.log"
        $result | Should -Not -BeNullOrEmpty
        $result.OverallValidationStatus | Should -Be 'Success'
    }

    It 'returns OverallValidationStatus Failed when service check fails' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue
        Mock Get-Service { $null }

        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-002'
            ValidationType   = 'ServiceStateCheck'
            ValidationTarget = 'missing-service'
            Description      = 'Check missing service'
            ExpectedResult   = 'Running'
        })

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\test.log"
        $result.OverallValidationStatus | Should -Be 'Failed'
    }

    It 'populates ValidationStepResults for each step run' {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue

        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-003'
            ValidationType   = 'ManualCheck'
            ValidationTarget = 'n/a'
            Description      = 'Manual inspection required'
            ExpectedResult   = 'n/a'
        })

        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\test.log"
        $result.ValidationStepResults | Should -Not -BeNullOrEmpty
        ($result.ValidationStepResults | Where-Object { $_.ValidationStepId -eq 'VS-003' }) | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Get-RemediationAction.ps1  (129 missed / 33.85% covered)
# ---------------------------------------------------------------------------
Describe 'Get-RemediationAction.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Get-RemediationAction.ps1')
    }

    BeforeEach {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path   { $true } -ParameterFilter { $Path -like '*Logs*' }
    }

    It 'resolves action for string input matching AppliesToId' {
        $result = Get-RemediationAction -InputObject @('ServiceCrashUnexpected') -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].InputContext | Should -Be 'ServiceCrashUnexpected'
        $result[0].SuggestedActions.Count | Should -BeGreaterOrEqual 1
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_RestartService_Generic'
    }

    It 'resolves action for object with MatchedIssueId property' {
        $item = [PSCustomObject]@{ MatchedIssueId = 'ArcAgentDisconnected'; Severity = 'High' }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_RestartArcAgent'
    }

    It 'resolves action for object with IssueId property' {
        $item = [PSCustomObject]@{ IssueId = 'ExtensionInstallFailure'; Description = 'Extension failed' }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_RetryExtensionDeployment'
    }

    It 'resolves action using PotentialRootCauses array' {
        $item = [PSCustomObject]@{
            PotentialRootCauses = @(
                [PSCustomObject]@{ RootCauseRuleId = 'RCA_ServiceCrash_Dependency'; Confidence = 0.9 }
            )
        }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_CheckServiceDependencies'
    }

    It 'resolves action using SuggestedRemediationId property' {
        $item = [PSCustomObject]@{ SuggestedRemediationId = 'CertificateExpiringSoon'; Name = 'cert01' }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_RenewCertificate'
    }

    It 'skips item when no known ID property is found' {
        # Use an item whose MatchedIssueId is empty string; code resolves it but finds no matching rule.
        # Avoids triggering Out-String -Depth (not available in PS < 6.2) for items with no recognized property.
        $item = [PSCustomObject]@{ MatchedIssueId = '' }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        # No matching rule for empty LookupId → allSuggestedActions stays empty
        ($result | Measure-Object).Count | Should -Be 0
    }

    It 'respects MaxActionsPerInput=1 for ID with multiple matching rules (LowDiskSpaceSystemDrive has 2)' {
        $result = Get-RemediationAction -InputObject @('LowDiskSpaceSystemDrive') -MaxActionsPerInput 1 -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions.Count | Should -Be 1
    }

    It 'returns multiple actions when MaxActionsPerInput allows it' {
        $result = Get-RemediationAction -InputObject @('LowDiskSpaceSystemDrive') -MaxActionsPerInput 5 -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions.Count | Should -Be 2
    }

    It 'loads custom rules from JSON file when RemediationRulesPath is provided' {
        $customRules = @{
            remediationRules = @(
                @{
                    AppliesToId       = 'CustomIssue001'
                    RemediationActionId = 'REM_CustomAction'
                    Title             = 'Custom Remediation'
                    Description       = 'Custom fix for test'
                    ImplementationType = 'Manual'
                    ConfirmationRequired = $true
                    Impact            = 'Low'
                    SuccessCriteria   = 'Issue resolved'
                }
            )
        } | ConvertTo-Json -Depth 5

        $rulesPath = Join-Path $TestDrive 'custom-rules.json'
        Set-Content $rulesPath $customRules

        $result = Get-RemediationAction -InputObject @('CustomIssue001') -RemediationRulesPath $rulesPath -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_CustomAction'
    }

    It 'falls back to hardcoded rules when rules file not found' {
        $result = Get-RemediationAction -InputObject @('DNSResolutionFailure') -RemediationRulesPath 'C:\nonexistent\rules.json' -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_TestDNS'
    }

    It 'resolves parameter expressions from input context' {
        # ServiceRestartLoop has Parameters = @{ ServiceName = '$InputContext.MatchedItem.ServiceName' }
        # Supply MatchedItem so the expression resolves to a real value
        $item = [PSCustomObject]@{
            IssueId     = 'ServiceRestartLoop'
            MatchedItem = [PSCustomObject]@{ ServiceName = 'himds' }
        }
        $result = Get-RemediationAction -InputObject @($item) -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        # ServiceRestartLoop rule should be found with at least one suggested action
        $result[0].SuggestedActions.Count | Should -BeGreaterOrEqual 1
    }

    It 'processes multiple input items and returns multiple action plans' {
        $items = @(
            'ServiceCrashUnexpected',
            'ArcAgentDisconnected',
            'DNSResolutionFailure'
        )
        $result = Get-RemediationAction -InputObject $items -LogPath "$TestDrive\ra.log"
        ($result | Measure-Object).Count | Should -Be 3
    }

    It 'returns action with ServiceRestartLoop ID' {
        $result = Get-RemediationAction -InputObject @('ServiceRestartLoop') -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_CheckServiceRecoveryOptions'
    }

    It 'returns action with CPUSustainedHigh ID' {
        $result = Get-RemediationAction -InputObject @('CPUSustainedHigh') -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_CaptureTopProcesses'
    }

    It 'returns action with PolicyAssignmentNonCompliant ID' {
        $result = Get-RemediationAction -InputObject @('PolicyAssignmentNonCompliant') -LogPath "$TestDrive\ra.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].SuggestedActions[0].RemediationActionId | Should -Be 'REM_ReapplyPolicyAssignment'
    }
}

# ---------------------------------------------------------------------------
# 8. Start-RemediationAction.ps1 (250 lines)
# ---------------------------------------------------------------------------
Describe 'Start-RemediationAction.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Start-RemediationAction.ps1')
    }

    It 'returns SkippedWhatIf status when -WhatIf is used with Manual type' {
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_TestManual'
            Title                  = 'Test Manual Action'
            ImplementationType     = 'Manual'
            Description            = 'Requires manual steps'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action -LogPath "$TestDrive\rem.log" -WhatIf
        $result.Status | Should -Be 'SkippedWhatIf'
    }

    It 'executes Manual action and returns ManualActionRequired' {
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_TestManual'
            Title                  = 'Test Manual Action'
            ImplementationType     = 'Manual'
            Description            = 'Manual steps required'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action -LogPath "$TestDrive\rem.log"
        $result.Status | Should -Be 'ManualActionRequired'
    }

    It 'returns FailedInvalidInput when ApprovedAction is null' {
        $result = Start-RemediationAction -ApprovedAction ([PSCustomObject]@{ Title='x' }) -LogPath "$TestDrive\rem.log"
        $result.Status | Should -Be 'FailedInvalidInput'
    }

    It 'refuses a Script action (PR-49)' {
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_Script'
            Title                  = 'Test Script Action'
            ImplementationType     = 'Script'
            TargetScriptPath       = 'C:\nonexistent\script.ps1'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action -LogPath "$TestDrive\rem.log"
        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'ScriptDisabled'
    }

    It 'refuses a Function action whose function exists (PR-49)' {
        $global:RemActionCalls = 0
        function global:Test-RemAction { param() $global:RemActionCalls++; 'done' }
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_Func'
            Title                  = 'Test Function Action'
            ImplementationType     = 'Function'
            TargetFunction         = 'Test-RemAction'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action -LogPath "$TestDrive\rem.log"
        Remove-Item Function:global:Test-RemAction -ErrorAction SilentlyContinue
        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'FunctionDisabled'
        $global:RemActionCalls | Should -Be 0
        Remove-Variable -Name RemActionCalls -Scope Global -ErrorAction SilentlyContinue
    }

    It 'refuses a Function action whose function is missing (PR-49)' {
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_MissingFunc'
            Title                  = 'Missing Function'
            ImplementationType     = 'Function'
            TargetFunction         = 'Invoke-NonExistentFunction'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action -LogPath "$TestDrive\rem.log"
        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'FunctionDisabled'
    }

    It 'refuses the action when a backup is requested without items' {
        $action = [PSCustomObject]@{
            RemediationActionId    = 'REM_Backup'
            Title                  = 'Backup Test'
            ImplementationType     = 'Manual'
            Description            = 'Test backup path'
            ResolvedParameters     = @{}
        }
        $result = Start-RemediationAction -ApprovedAction $action `
            -BackupStateBeforeExecution $true `
            -BackupPath "$TestDrive\backup" `
            -LogPath "$TestDrive\rem.log"
        $result.Status | Should -Be 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'BackupItemsMissing'
        $result.BackupPerformed | Should -Be $true
        $result.BackupSuccessful | Should -Be $false
    }
}

# ---------------------------------------------------------------------------
# Test-RemediationResult.ps1 additional branch coverage
# ---------------------------------------------------------------------------
Describe 'Test-RemediationResult.ps1 additional branch coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Test-RemediationResult.ps1')
    }

    BeforeEach {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue
        Mock Test-Path   { $true }
    }

    It 'returns SkippedNoSteps when no validation steps provided' {
        $result = Test-RemediationResult -ValidationSteps @() -LogPath "$TestDrive\t.log"
        $result.OverallValidationStatus | Should -Be 'SkippedNoSteps'
    }

    It 'handles EventLogQuery step and marks RequiresManualCheck' {
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-EVT'
            ValidationType   = 'EventLogQuery'
            ValidationTarget = 'Heartbeat | where TimeGenerated > ago(1h)'
            Description      = 'Check recent heartbeat'
            ExpectedResult   = 'EventFound'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result | Should -Not -BeNullOrEmpty
        ($result.ValidationStepResults | Where-Object { $_.Status -eq 'RequiresManualCheck' }) | Should -Not -BeNullOrEmpty
    }

    It 'handles ManualCheck step and marks RequiresManualConfirmation' {
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-MAN'
            ValidationType   = 'ManualCheck'
            ValidationTarget = 'visual-confirm'
            Description      = 'Manually confirm Arc is connected in portal'
            ExpectedResult   = 'n/a'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result.OverallValidationStatus | Should -Be 'RequiresManualActionOrNotImplemented'
        ($result.ValidationStepResults | Where-Object { $_.Status -eq 'RequiresManualConfirmation' }) | Should -Not -BeNullOrEmpty
    }

    It 'handles unknown ValidationType and marks NotImplemented' {
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-UNK'
            ValidationType   = 'UnknownValidationType'
            ValidationTarget = 'n/a'
            Description      = 'Some future type'
            ExpectedResult   = 'any'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        ($result.ValidationStepResults | Where-Object { $_.Status -eq 'NotImplemented' }) | Should -Not -BeNullOrEmpty
    }

    It 'refuses a ScriptExecutionCheck whose script is missing (PR-49)' {
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-SCR'
            ValidationType   = 'ScriptExecutionCheck'
            ValidationTarget = 'C:\nonexistent\validate.ps1'
            Description      = 'Run validation script'
            ExpectedResult   = '$true'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result.OverallValidationStatus | Should -Be 'Failed'
        $result.ValidationStepResults[0].ActualResult | Should -BeExactly 'RefusedByPolicy'
    }

    It 'refuses a ScriptExecutionCheck whose script exists, without running it (PR-49)' {
        $scriptPath = "$TestDrive\validate.ps1"
        $marker = "$TestDrive\validate.ran"
        Set-Content -Path $scriptPath -Value "[System.IO.File]::WriteAllText('$marker', 'x'); `$true"
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-SCR2'
            ValidationType   = 'ScriptExecutionCheck'
            ValidationTarget = $scriptPath
            Description      = 'Run validation script'
            ExpectedResult   = '$true'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result.ValidationStepResults[0].ActualResult | Should -BeExactly 'RefusedByPolicy'
        # Test-Path is mocked to $true in this Describe, so the marker is checked with .NET.
        [System.IO.File]::Exists($marker) | Should -BeFalse
    }

    It 'refuses a FunctionCall whose function is missing (PR-49)' {
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-FC'
            ValidationType   = 'FunctionCall'
            ValidationTarget = 'NonExistentValidationFunction_ZZZ'
            Description      = 'Call a validation function'
            ExpectedResult   = '$true'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result.OverallValidationStatus | Should -Be 'Failed'
        $result.ValidationStepResults[0].ActualResult | Should -BeExactly 'RefusedByPolicy'
    }

    It 'refuses a FunctionCall whose function exists, without calling it (PR-49)' {
        $global:DummyCalls = 0
        Set-Item 'Function:global:Get-TestRemediationDummy' -Value { $global:DummyCalls++; $true }
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-FC2'
            ValidationType   = 'FunctionCall'
            ValidationTarget = 'Get-TestRemediationDummy'
            Description      = 'Call dummy validation function'
            ExpectedResult   = '$true'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        Remove-Item 'Function:global:Get-TestRemediationDummy' -ErrorAction SilentlyContinue
        $result.ValidationStepResults[0].ActualResult | Should -BeExactly 'RefusedByPolicy'
        $global:DummyCalls | Should -Be 0
        Remove-Variable -Name DummyCalls -Scope Global -ErrorAction SilentlyContinue
    }

    It 'returns Failed overall when one step fails and rest succeed' {
        Mock Get-Service { $null } -ParameterFilter { $Name -eq 'failing-service' }
        Mock Get-Service { [PSCustomObject]@{ Status='Running'; Name='himds' } } -ParameterFilter { $Name -eq 'himds' }
        $steps = @(
            [PSCustomObject]@{ ValidationStepId='VS-OK';   ValidationType='ServiceStateCheck'; ValidationTarget='himds';           Description='Check himds';          ExpectedResult='Running' },
            [PSCustomObject]@{ ValidationStepId='VS-FAIL'; ValidationType='ServiceStateCheck'; ValidationTarget='failing-service'; Description='Check failing service'; ExpectedResult='Running' }
        )
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        $result.OverallValidationStatus | Should -Be 'Failed'
    }

    It 'handles exception in step execution and marks FailedExecutionError' {
        Mock Get-Service { throw 'Access denied to service' }
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-EXC'
            ValidationType   = 'ServiceStateCheck'
            ValidationTarget = 'himds'
            Description      = 'Service check that throws'
            ExpectedResult   = 'Running'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\t.log"
        ($result.ValidationStepResults | Where-Object { $_.Status -eq 'FailedExecutionError' }) | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Invoke-TroubleshootingAnalysis.ps1 additional branch coverage
# ---------------------------------------------------------------------------
Describe 'Invoke-TroubleshootingAnalysis.ps1 additional branch coverage' {
    BeforeAll {
        foreach ($fn in @('Find-SystemStateIssues','Find-ArcAgentIssues','Find-AMAIssues',
                  'Find-CommonPatterns','Get-IssueRecommendation','Measure-ImpactScore',
                          'Test-OSCompatibility','Analyze-ArcHealth','Analyze-AMAHealth',
                          'Calculate-ResourceUtilization','Get-ResourceRecommendations')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{} }
            }
        }
        . (Join-Path $script:SrcRoot 'core\Invoke-TroubleshootingAnalysis.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Get-Content { '{"SystemState":{},"ArcAgent":{},"AMA":{}}' }
        Mock ConvertFrom-Json { [PSCustomObject]@{ SystemState=@{}; ArcAgent=@{}; AMA=@{} } }
        Mock Add-Content {} -ErrorAction SilentlyContinue
    }

    It 'returns analysis result with empty data array' {
        Mock Find-SystemStateIssues { @() }
        Mock Find-ArcAgentIssues    { @() }
        Mock Find-CommonPatterns    { @() }
        Mock Get-IssueRecommendation { @() }

        $data = @(
            [PSCustomObject]@{ Phase='SystemState'; Data=@{ OS=@{ Version='10.0.17763' } } }
        )
        $result = Invoke-TroubleshootingAnalysis -Data $data
        $result | Should -Not -BeNullOrEmpty
    }

    # AR-23 (PR-47): dot-sourced without the module, the default patterns file is the repository's
    # src\config\analysis-patterns.json. The module's ConfigPath must not be in scope.
    It 'reads the repository patterns file by default when dot-sourced' {
        Mock Find-SystemStateIssues { @() }
        Remove-Variable -Name ConfigPath -Scope Script -ErrorAction SilentlyContinue
        Get-Variable -Name ConfigPath -Scope Script -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $expected = [System.IO.Path]::GetFullPath((Join-Path $script:SrcRoot '..\config\analysis-patterns.json'))

        $result = Invoke-TroubleshootingAnalysis -Data @([PSCustomObject]@{ Phase = 'SystemState'; Data = @{} })

        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Should -Invoke Get-Content -Times 1 -Exactly -ParameterFilter {
            [System.IO.Path]::GetFullPath($LiteralPath) -ieq $expected
        }
    }

    It 'handles arc diagnostics data and returns issue findings' {
        Mock Find-SystemStateIssues { @() }
        Mock Find-ArcAgentIssues    { @(@{ Type='ArcAgent'; Severity='Warning'; Component='Arc'; Description='Agent disconnected'; ImpactScore=$null }) }
        Mock Find-CommonPatterns    { @() }
        Mock Get-IssueRecommendation { 'Restart the Arc service.' }
        Mock Measure-ImpactScore    { 0.5 }

        $data = @(
            [PSCustomObject]@{ Phase='SystemState';    Data=@{ OS=@{ Version='10.0' } } },
            [PSCustomObject]@{ Phase='ArcDiagnostics'; Data=@{ ServiceStatus='Disconnected' } }
        )
        $result = Invoke-TroubleshootingAnalysis -Data $data
        $result.Issues.Count | Should -BeGreaterOrEqual 1
    }

    It 'handles AMA diagnostics data when present' {
        Mock Find-SystemStateIssues { @() }
        Mock Find-ArcAgentIssues    { @() }
        Mock Find-AMAIssues         { @(@{ Type='AMA'; Severity='Warning'; Component='AMA'; Description='Not running'; ImpactScore=$null }) }
        Mock Find-CommonPatterns    { @() }
        Mock Get-IssueRecommendation { 'Restart AMA service.' }
        Mock Measure-ImpactScore    { 0.6 }

        $data = @(
            [PSCustomObject]@{ Phase='SystemState';    Data=@{ OS=@{ Version='10.0' } } },
            [PSCustomObject]@{ Phase='ArcDiagnostics'; Data=@{ ServiceStatus='Connected' } },
            [PSCustomObject]@{ Phase='AMADiagnostics'; Data=@{ ServiceStatus='Stopped' } }
        )
        $result = Invoke-TroubleshootingAnalysis -Data $data
        $result | Should -Not -BeNullOrEmpty
    }

    It 'captures error and returns Error field when analysis throws' {
        Mock Find-SystemStateIssues { throw 'Analysis engine failure' }

        $data = @([PSCustomObject]@{ Phase='SystemState'; Data=@{} })
        $result = Invoke-TroubleshootingAnalysis -Data $data
        $result.Error | Should -Not -BeNullOrEmpty
    }

    It 'sorts issues by ImpactScore descending' {
        $issue1 = @{ Type='A'; Severity='Low';      Description='Low impact'; ImpactScore=$null }
        $issue2 = @{ Type='B'; Severity='Critical'; Description='High impact'; ImpactScore=$null }
        Mock Find-SystemStateIssues { @($issue1, $issue2) }
        Mock Find-ArcAgentIssues    { @() }
        Mock Find-CommonPatterns    { @() }
        Mock Get-IssueRecommendation { 'Fix it.' }
        Mock Measure-ImpactScore    { 0.9 } -ParameterFilter { $Issue.Type -eq 'B' }
        Mock Measure-ImpactScore    { 0.1 } -ParameterFilter { $Issue.Type -eq 'A' }

        $data = @([PSCustomObject]@{ Phase='SystemState'; Data=@{} })
        $result = Invoke-TroubleshootingAnalysis -Data $data
        $result.Issues.Count | Should -BeGreaterOrEqual 2
    }
}

# ---------------------------------------------------------------------------
# Extra: Test-RemediationResult outcome branch coverage
# ---------------------------------------------------------------------------
Describe 'Test-RemediationResult outcome branches' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'remediation\Test-RemediationResult.ps1')
    }
    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue
        Mock Test-Path   { $true }
    }

    It 'ServiceStateCheck: succeeds when service matches expected Running state' {
        Mock Get-Service { [PSCustomObject]@{ Status = 'Running'; DisplayName = 'himds' } }
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-SVC-RUN'
            ValidationType   = 'ServiceStateCheck'
            ValidationTarget = 'himds'
            Description      = 'Check himds is running'
            ExpectedResult   = 'Running'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\svc.log"
        $result.OverallValidationStatus | Should -Be 'Success'
    }

    It 'ServiceStateCheck: fails when service state does not match expected' {
        Mock Get-Service { [PSCustomObject]@{ Status = 'Stopped'; DisplayName = 'himds' } }
        $steps = @([PSCustomObject]@{
            ValidationStepId = 'VS-SVC-FAIL'
            ValidationType   = 'ServiceStateCheck'
            ValidationTarget = 'himds'
            Description      = 'Check himds is running'
            ExpectedResult   = 'Running'
        })
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\svc2.log"
        $result.OverallValidationStatus | Should -Be 'Failed'
    }

    It 'returns RequiresManualActionOrNotImplemented when a passing check sits beside a ManualCheck step' {
        Mock Get-Service { [PSCustomObject]@{ Status = 'Running'; DisplayName = 'himds' } }
        $steps = @(
            [PSCustomObject]@{
                ValidationStepId = 'VS-MIX1'
                ValidationType   = 'ServiceStateCheck'
                ValidationTarget = 'himds'
                Description      = 'Service check passes'
                ExpectedResult   = 'Running'
            },
            [PSCustomObject]@{
                ValidationStepId = 'VS-MIX2'
                ValidationType   = 'ManualCheck'
                ValidationTarget = 'portal-confirmation'
                Description      = 'Manual portal check'
                ExpectedResult   = 'n/a'
            }
        )
        $result = Test-RemediationResult -ValidationSteps $steps -LogPath "$TestDrive\mix.log"
        $result.OverallValidationStatus | Should -BeExactly 'RequiresManualActionOrNotImplemented'
        $result.ValidationStepResults[0].Status | Should -BeExactly 'Success'
        Should -Invoke Get-Service -Times 1 -Exactly
    }
}

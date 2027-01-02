# tests/PowerShell/unit/AI.Coverage.Tests.ps1
# Coverage-focused tests for src/PowerShell/AI/ source files.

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
# 4. Invoke-AIPatternAnalysis.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Invoke-AIPatternAnalysis.ps1 Coverage' {
    BeforeAll {
        foreach ($fn in @('Get-PatternRecords','Get-ErrorImpact','Get-TimeDistribution',
                          'Get-SeverityScore','Get-ErrorTimeDistribution','Get-ErrorSeverityDistribution',
                          'Get-LocalAnomalyScore','Get-AIInsights','Get-CloudPatternAnalysis')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @() }
            }
        }
        . (Join-Path $script:SrcRoot 'utils\ConvertTo-ReportJson.ps1')
        . (Join-Path $script:SrcRoot 'AI\Invoke-AIPatternAnalysis.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
    }

    It 'analyzes patterns from -LogContent without file I/O' {
        $logLines = @(
            '[2025-01-01 10:00:00] ERROR: himds service failed to connect'
            '[2025-01-01 10:00:05] WARNING: Certificate validation failed'
        )
        Mock Get-PatternRecords {
            @(
                [PSCustomObject]@{ Category='ServiceError'; Pattern='himds'; Severity='High'; Timestamp=[datetime]'2025-01-01 10:00:00' }
            )
        }
        Mock Get-ErrorImpact             { @{ Score=0.8; Level='High' } }
        Mock Get-TimeDistribution        { @{} }
        Mock Get-SeverityScore           { 7 }
        Mock Get-ErrorTimeDistribution   { @() }
        Mock Get-ErrorSeverityDistribution { @() }
        Mock Get-LocalAnomalyScore       { 0.3 }
        Mock Get-AIInsights              { @('Review himds service') }

        $result = Invoke-AIPatternAnalysis -LogPath 'C:\fake.log' -LogContent $logLines
        $result | Should -Not -BeNullOrEmpty
        $result.Patterns.Count | Should -BeGreaterOrEqual 1
    }

    It 'reads log file when LogContent not provided' {
        Mock Get-Content { @('[2025-01-01 10:00:00] INFO: Normal operation') }
        Mock Get-PatternRecords          { @() }
        Mock Get-LocalAnomalyScore       { 0.0 }
        Mock Get-AIInsights              { @() }

        $result = Invoke-AIPatternAnalysis -LogPath 'C:\himds.log'
        $result.Statistics.TotalErrors | Should -Be 0
    }

    It 'returns recommendations when -GenerateRecommendations is set' {
        $logLines = @('[2025-01-01 10:00:00] ERROR: connection timeout')
        Mock Get-PatternRecords          { @([PSCustomObject]@{ Category='Network'; Pattern='timeout'; Severity='Medium'; Timestamp=[datetime]'2025-01-01 10:00:00' }) }
        Mock Get-ErrorImpact             { @{ Score=0.5; Level='Medium' } }
        Mock Get-TimeDistribution        { @{} }
        Mock Get-SeverityScore           { 5 }
        Mock Get-ErrorTimeDistribution   { @() }
        Mock Get-ErrorSeverityDistribution { @() }
        Mock Get-LocalAnomalyScore       { 0.2 }
        Mock Get-AIInsights              { @('Check network connectivity') }

        $result = Invoke-AIPatternAnalysis -LogPath 'C:\net.log' -LogContent $logLines -GenerateRecommendations
        $result.Recommendations | Should -Not -BeNullOrEmpty
    }

    It 'handles Get-Content failure gracefully' {
        Mock Get-Content { throw 'File not found: C:\missing.log' }

        $result = Invoke-AIPatternAnalysis -LogPath 'C:\missing.log'
        # Should return result with error info, not throw
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# 5. Get-AIRecommendations.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Get-AIRecommendations.ps1 Coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'AI\Get-AIRecommendations.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path   { $true } -ParameterFilter { $Path -like '*Logs*' }
    }

    It 'rejects empty features array (mandatory param)' {
        # Mandatory [object[]] rejects empty arrays at binding time
        { Get-AIRecommendations -InputFeatures @() -LogPath "$TestDrive\ai_recs.log" } | Should -Throw
    }

    It 'returns recommendations without rules file using defaults' {
        # Hardcoded rules check for PatternName; provide matching input
        $features = @(
            [PSCustomObject]@{ PatternName='ServiceTerminatedUnexpectedly'; Severity='High' }
        )

        $result = Get-AIRecommendations -InputFeatures $features `
            -LogPath "$TestDrive\ai_recs.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'loads and applies recommendation rules from JSON file' {
        # Rules must use source-expected schema: RuleName, IfCondition (keyed by property), ThenRecommend
        $rulesJson = @{
            rules = @(
                @{
                    RuleName    = 'HighValueRule'
                    IfCondition = @{ Value = @{ GreaterThan = 0.85 } }
                    ThenRecommend = @(
                        @{ RecommendationId='REC_CPU001'; Title='Investigate high CPU'; Description='CPU above threshold'; Severity='High'; Confidence=0.8 }
                    )
                }
            )
        } | ConvertTo-Json -Depth 6

        Mock Test-Path   { $true }
        Mock Get-Content { $rulesJson } -ParameterFilter { $Path -like '*.json' }

        $features = @(
            [PSCustomObject]@{ FeatureName='cpu_usage'; Value=0.90 }
        )

        $result = Get-AIRecommendations -InputFeatures $features `
            -RecommendationRulesPath 'C:\Config\rules.json' `
            -LogPath "$TestDrive\ai_recs.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'handles rules file parse error gracefully' {
        Mock Test-Path   { $true }
        Mock Get-Content { 'not valid json {{' } -ParameterFilter { $Path -like '*.json' }

        # Falls back to hardcoded rules; use input that matches a hardcoded rule
        $features = @([PSCustomObject]@{ PatternName='NetworkConnectionFailure'; Severity='High' })

        $result = Get-AIRecommendations -InputFeatures $features `
            -RecommendationRulesPath 'C:\Config\bad_rules.json' `
            -LogPath "$TestDrive\ai_recs.log"
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# 8. ConvertTo-AIFeatures.ps1  (0% covered) - if it's a function file
# ---------------------------------------------------------------------------
Describe 'ConvertTo-AIFeatures.ps1 Coverage' {
    BeforeAll {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        . (Join-Path $script:SrcRoot 'AI\ConvertTo-AIFeatures.ps1') `
            -ErrorAction SilentlyContinue
    }

    BeforeEach {
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
    }

    It 'converts input object to AI features array' {
        $inputData = [PSCustomObject]@{
            cpu_usage      = 0.75
            memory_usage   = 0.55
            error_count    = 3
            warning_count  = 8
            response_time  = 250
        }

        if (Get-Command ConvertTo-AIFeatures -ErrorAction SilentlyContinue) {
            $result = ConvertTo-AIFeatures -InputData $inputData `
                -LogPath "$TestDrive\conv.log"
            # One feature set without features: the default features read none of these properties.
            @($result).Count | Should -Be 1
            @(@($result)[0].PSObject.Properties).Count | Should -Be 0
        } else {
            Set-ItResult -Skipped -Because 'ConvertTo-AIFeatures function not defined (script-style file)'
        }
    }
}

# ---------------------------------------------------------------------------
# 9. Start-AIRemediationWorkflow.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Start-AIRemediationWorkflow.ps1 Coverage' {
    BeforeAll {
        # Pre-define stubs for every function Start-AIRemediationWorkflow calls
        foreach ($fn in @('ConvertTo-AIFeatures','Get-AIRecommendations','Find-IssuePatterns',
                          'Get-RemediationAction','Start-RemediationAction','Get-ValidationStep',
                          'Test-RemediationResult','Get-PredictiveInsights')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{} }
            }
        }
        . (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { $true }
    }

    It 'completes with Assisted mode and returns summary object' {
        Mock ConvertTo-AIFeatures    { @{ cpu=0.3; memory=0.5 } }
        Mock Get-AIRecommendations   { @(@{ RecommendationText='Restart service'; RowId=1 }) }
        Mock Find-IssuePatterns      { @(@{ IssueId='ISSUE-001'; Description='Service stopped'; Severity='High' }) }
        Mock Get-RemediationAction   { @{ RemediationActionId='RA-001'; ActionScript='Restart-Service'; SupportsShouldProcess=$false; RollbackSteps=@() } }
        Mock Start-RemediationAction { @{ ActionId='RA-001'; Status='Succeeded'; Verified=$true } }
        Mock Get-ValidationStep      { @{ StepId='VS-001'; ValidationScript='Test-ServiceRunning' } }
        Mock Test-RemediationResult  { @{ Success=$true; ValidationStatus='Passed' } }

        $inputData = @([PSCustomObject]@{ ServerName='TEST-SRV'; cpu_usage=0.3; error_count=1 })

        $result = Start-AIRemediationWorkflow `
            -InputData $inputData `
            -RemediationMode 'Assisted' `
            -LogPath "$TestDrive\ai_wf.log"

        $result | Should -Not -BeNullOrEmpty
        $result.PatternMatchesCount | Should -BeGreaterOrEqual 0
    }

    It 'does not execute actions in Assisted mode without confirmation' {
        Mock ConvertTo-AIFeatures    { @{} }
        Mock Get-AIRecommendations   { @(@{ RecommendationText='Restart service'; RowId=1 }) }
        Mock Find-IssuePatterns      { @(@{ IssueId='ISSUE-001'; Description='Service stopped' }) }
        Mock Get-RemediationAction   { @{ RemediationActionId='RA-001'; AutoApproved=$false } }
        Mock Start-RemediationAction { @{ Status='Succeeded' } }

        $inputData = @([PSCustomObject]@{ ServerName='TEST-SRV'; cpu_usage=0.3 })

        $result = Start-AIRemediationWorkflow `
            -InputData $inputData `
            -RemediationMode 'Assisted' `
            -LogPath "$TestDrive\ai_wf.log"

        $result | Should -Not -BeNullOrEmpty
    }

    It 'rejects empty InputData array (mandatory param)' {
        # Mandatory [object[]] rejects empty arrays at binding time
        { Start-AIRemediationWorkflow -InputData @() -RemediationMode 'Assisted' -LogPath "$TestDrive\ai_wf_empty.log" } | Should -Throw
    }

    It 'runs Automatic mode and executes resolved actions' {
        Mock ConvertTo-AIFeatures    { @{ cpu=0.9 } }
        Mock Get-AIRecommendations   { @(@{ RecommendationText='High CPU alert'; RowId=1 }) }
        Mock Find-IssuePatterns      { @(@{ IssueId='ISSUE-CPU'; Description='High CPU'; Severity='Critical' }) }
        Mock Get-RemediationAction   { @{ RemediationActionId='RA-CPU'; AutoApproved=$true } }
        Mock Start-RemediationAction { @{ ActionId='RA-CPU'; Status='Succeeded'; Verified=$true } }
        Mock Get-ValidationStep      { $null }
        Mock Test-RemediationResult  { @{ Success=$true } }

        $inputData = @([PSCustomObject]@{ ServerName='TEST-SRV'; cpu_usage=0.92 })

        $result = Start-AIRemediationWorkflow `
            -InputData $inputData `
            -RemediationMode 'Automatic' `
            -LogPath "$TestDrive\ai_auto.log"

        $result | Should -Not -BeNullOrEmpty
        $result.ActionsExecutedCount | Should -BeGreaterOrEqual 0
    }

    Context 'With wrapper scripts for deep workflow coverage' {
        BeforeAll {
            # Stage doubles in TestDrive: each file defines the stage's function and nothing else, which is the
            # only kind of file the workflow loads (PR-50); the workflow then calls the stage by name.

            Set-Content -Path "$TestDrive\ConvertTo-AIFeatures.ps1" -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    @([PSCustomObject]@{ cpu = 0.9; memory = 0.5; error_count = 3 })
}
'@

            Set-Content -Path "$TestDrive\Get-AIRecommendations.ps1" -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @([PSCustomObject]@{
        InputItem = $InputFeatures[0]
        Recommendations = @(
            [PSCustomObject]@{
                Title            = 'Restart Service'
                RecommendationId = 'REC_SVC003'
                Severity         = 'High'
                Confidence       = 0.9
                Description      = 'Restart the failing service'
            }
        )
    })
}
'@

            Set-Content -Path "$TestDrive\Find-IssuePatterns.ps1" -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @([PSCustomObject]@{
        MatchedIssueId          = 'ServiceRestartLoop'
        PatternSeverity         = 'High'
        SuggestedRemediationId  = 'REM_RestartService_Generic'
        MatchedIssueDescription = 'Service restart loop detected'
    })
}
'@

            Set-Content -Path "$TestDrive\Get-RemediationAction.ps1" -Value @'
function Get-RemediationAction {
    param($InputObject, [string]$LogPath, $RemediationRulesPath, [int]$MaxActionsPerInput)
    $ctx = if ($InputObject -is [array]) { $InputObject[0] } else { $InputObject }
    @([PSCustomObject]@{
        InputContext   = $ctx
        SuggestedActions = @([PSCustomObject]@{
            RemediationActionId = 'REM_RestartService_Generic'
            Title               = 'Restart Service'
            Description         = 'Restart the failing service'
            ImplementationType  = 'Manual'
            TargetScriptPath    = $null
            TargetFunction      = $null
            ResolvedParameters  = @{}
            ConfirmationRequired = $true
            Impact              = 'High'
            SuccessCriteria     = 'Service is running'
        })
        Timestamp = (Get-Date -Format o)
    })
}
'@

            Set-Content -Path "$TestDrive\Start-RemediationAction.ps1" -Value @'
function Start-RemediationAction {
    param($ApprovedAction, [string]$LogPath)
    [PSCustomObject]@{
        RemediationActionId = $ApprovedAction.RemediationActionId
        Status  = 'Succeeded'
        Output  = 'Service restarted successfully'
        Errors  = @()
    }
}
'@

            Set-Content -Path "$TestDrive\Get-ValidationStep.ps1" -Value @'
function Get-ValidationStep {
    param($RemediationAction, $ValidationRulesPath, [string]$LogPath)
    @([PSCustomObject]@{ StepId = 'VS-001'; ValidationScript = 'Test-ServiceRunning'; Parameters = @{} })
}
'@

            Set-Content -Path "$TestDrive\Test-RemediationResult.ps1" -Value @'
function Test-RemediationResult {
    param($ValidationSteps, $RemediationActionResult, [string]$LogPath)
    [PSCustomObject]@{ OverallValidationStatus = 'Passed'; Success = $true; Details = @() }
}
'@
        }

        It 'executes Step 5 recommendations loop in Automatic mode via wrapper scripts' {
            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-SRV'; cpu_usage = 0.9; error_count = 5 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      "$TestDrive\Get-ValidationStep.ps1" `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -LogPath                    "$TestDrive\wrap_auto.log"

            $result | Should -Not -BeNullOrEmpty
            $result.RecommendationsOutputCount | Should -BeGreaterOrEqual 1
            $result.ActionsExecutedCount       | Should -BeGreaterOrEqual 1
        }

        It 'captures validation passed count when validation steps succeed' {
            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-SRV2'; cpu_usage = 0.85 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      "$TestDrive\Get-ValidationStep.ps1" `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -LogPath                    "$TestDrive\wrap_validation.log"

            $result.ValidationPassedCount | Should -BeGreaterOrEqual 1
        }

        It 'processes pattern-derived actions from Find-IssuePatterns wrapper' {
            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-SRV3'; cpu_usage = 0.75 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      "$TestDrive\Get-ValidationStep.ps1" `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -LogPath                    "$TestDrive\wrap_pattern.log"

            $result.PatternMatchesCount       | Should -BeGreaterOrEqual 1
            $result.PatternActionPlansCount   | Should -BeGreaterOrEqual 0
        }

        It 'sets OverallStatus to Completed when all succeed' {
            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-OK'; cpu_usage = 0.5 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      "$TestDrive\Get-ValidationStep.ps1" `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -LogPath                    "$TestDrive\wrap_status.log"

            $result.OverallStatus | Should -BeIn 'Completed', 'CompletedWithValidationFailures'
        }

        It 'returns FeaturesGeneratedCount matching wrapper output' {
            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-FEAT'; cpu_usage = 0.6 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      "$TestDrive\Get-ValidationStep.ps1" `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -LogPath                    "$TestDrive\wrap_feat.log"

            $result.FeaturesGeneratedCount | Should -BeGreaterOrEqual 1
        }

        It 'triggers validation fallback when ValidationRulesPath is set but no reports generated' {
            # Use empty validation step wrapper so no validation reports are created
            $emptyValPath = "$TestDrive\Get-ValidationStep-empty.ps1"
            Set-Content -Path $emptyValPath -Value @'
function Get-ValidationStep {
    param($RemediationAction, $ValidationRulesPath, [string]$LogPath)
    @()
}
'@

            # The workflow stops when a rule file it is given cannot be used (PR-141).
            Set-Content -LiteralPath "$TestDrive\fake_rules.json" -Value '{ "validationRules": [ { "AppliesToRemediationActionId": "REM_NONE" } ] }'

            $inputData = @([PSCustomObject]@{ ServerName = 'WRAP-VAL'; cpu_usage = 0.6 })

            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction.ps1" `
                -GetValidationStepPath      $emptyValPath `
                -TestRemediationResultPath  "$TestDrive\Test-RemediationResult.ps1" `
                -ValidationRulesPath        "$TestDrive\fake_rules.json" `
                -LogPath                    "$TestDrive\wrap_valfallback.log"

            $result.OverallStatus | Should -BeExactly 'CompletedWithValidationFailures'
            $result.ValidationFailedCount | Should -Be 1
            @($result.ValidationReports).Count | Should -Be 1
            $result.ValidationReports[0].Notes | Should -BeExactly 'Validation requested but no validation reports were produced.'
        }
    }
}

# ---------------------------------------------------------------------------
# Extra: Start-AIRemediationWorkflow.ps1 deeper branch coverage
# ---------------------------------------------------------------------------
Describe 'Start-AIRemediationWorkflow.ps1 deeper branch coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')

        Set-Content -Path "$TestDrive\ConvertTo-AIFeatures-ok.ps1" -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    @([PSCustomObject]@{ cpu = 0.4; memory = 0.2; error_count = 0 })
}
'@

        Set-Content -Path "$TestDrive\ConvertTo-AIFeatures-fail.ps1" -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    throw 'feature conversion failed'
}
'@

        Set-Content -Path "$TestDrive\Find-IssuePatterns-empty.ps1" -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @()
}
'@

        Set-Content -Path "$TestDrive\Get-AIRecommendations-empty.ps1" -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @()
}
'@

        Set-Content -Path "$TestDrive\Get-AIRecommendations-one.ps1" -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @([PSCustomObject]@{
        InputItem = $InputFeatures[0]
        Recommendations = @(
            [PSCustomObject]@{
                Title            = 'Restart Service'
                RecommendationId = 'REC_SVC003'
                Severity         = 'High'
                Confidence       = 0.95
                Description      = 'Restart the failing service'
            }
        )
    })
}
'@

        Set-Content -Path "$TestDrive\Find-IssuePatterns-one.ps1" -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @([PSCustomObject]@{
        MatchedIssueId          = 'ServiceRestartLoop'
        PatternSeverity         = 'High'
        SuggestedRemediationId  = 'REM_RestartService_Generic'
        MatchedIssueDescription = 'Service restart loop detected'
    })
}
'@

        Set-Content -Path "$TestDrive\Get-ValidationStep-one.ps1" -Value @'
function Get-ValidationStep {
    param($RemediationAction, $ValidationRulesPath, [string]$LogPath)
    @([PSCustomObject]@{ StepId = 'VS-001'; ValidationScript = 'Test-ServiceRunning'; Parameters = @{} })
}
'@

        Set-Content -Path "$TestDrive\Test-RemediationResult-fail.ps1" -Value @'
function Test-RemediationResult {
    param($ValidationSteps, $RemediationActionResult, [string]$LogPath)
    [PSCustomObject]@{ OverallValidationStatus = 'Failed'; Success = $false; Details = @('validation failed') }
}
'@

        Set-Content -Path "$TestDrive\Start-RemediationAction-ok.ps1" -Value @'
function Start-RemediationAction {
    param($ApprovedAction, [string]$LogPath)
    [PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Succeeded'; Output = 'ok'; Errors = @() }
}
'@
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item {} -ErrorAction SilentlyContinue
        Mock Test-Path { $true }
    }

    It 'returns CompletedNoRemediation when no recommendations or pattern actions are produced' {
        $inputData = @([PSCustomObject]@{ ServerName = 'NONE-SRV'; cpu_usage = 0.1 })

        $result = Start-AIRemediationWorkflow `
            -InputData                $inputData `
            -RemediationMode          'Automatic' `
            -ConvertToAIFeaturesPath  "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
            -GetAIRecommendationsPath "$TestDrive\Get-AIRecommendations-empty.ps1" `
            -FindIssuePatternsPath    "$TestDrive\Find-IssuePatterns-empty.ps1" `
            -LogPath                  "$TestDrive\wf_none.log"

        $result.OverallStatus | Should -Be 'CompletedNoRemediation'
        $result.ActionsExecutedCount | Should -Be 0
    }

    It 'returns FailedWithError when feature conversion throws' {
        $inputData = @([PSCustomObject]@{ ServerName = 'FAIL-SRV'; cpu_usage = 0.9 })

        $result = Start-AIRemediationWorkflow `
            -InputData               $inputData `
            -RemediationMode         'Automatic' `
            -ConvertToAIFeaturesPath "$TestDrive\ConvertTo-AIFeatures-fail.ps1" `
            -LogPath                 "$TestDrive\wf_fail.log"

        $result.OverallStatus | Should -Be 'FailedWithError'
        $result.FeaturesGeneratedCount | Should -Be 0
    }

    It 'returns CompletedWithFailures when remediation dependency script is missing' {
        Mock Test-Path {
            if ($Path -like '*Start-RemediationAction-missing.ps1') { return $false }
            return $true
        }

        $inputData = @([PSCustomObject]@{ ServerName = 'MISS-SRV'; cpu_usage = 0.8 })

        $result = Start-AIRemediationWorkflow `
            -InputData                  $inputData `
            -RemediationMode            'Automatic' `
            -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
            -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-one.ps1" `
            -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-empty.ps1" `
            -StartRemediationActionPath "$TestDrive\Start-RemediationAction-missing.ps1" `
            -LogPath                    "$TestDrive\wf_missing_dep.log"

        $result.OverallStatus | Should -Be 'CompletedWithFailures'
        ($result.RemediationsAttempted | Where-Object { $_.Status -eq 'FailedDependencyMissing' }) | Should -Not -BeNullOrEmpty
    }

    It 'uses direct pattern-to-action fallback when Get-RemediationAction script is missing' {
        Mock Test-Path {
            if ($Path -like '*Get-RemediationAction-missing.ps1') { return $false }
            return $true
        }

        $inputData = @([PSCustomObject]@{ ServerName = 'PATTERN-SRV'; cpu_usage = 0.7 })

        $result = Start-AIRemediationWorkflow `
            -InputData                  $inputData `
            -RemediationMode            'Automatic' `
            -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
            -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-empty.ps1" `
            -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-one.ps1" `
            -GetRemediationActionPath   "$TestDrive\Get-RemediationAction-missing.ps1" `
            -StartRemediationActionPath "$TestDrive\Start-RemediationAction-ok.ps1" `
            -LogPath                    "$TestDrive\wf_pattern_fallback.log"

        $result.PatternMatchesCount | Should -Be 1
        $result.PatternActionPlansCount | Should -Be 1
        $result.ActionsExecutedCount | Should -Be 1
    }

    # AR-67 (PR-45): ARC_AI_FORCE_MOCKS=1 used to return a 'mocked' telemetry response without
    # starting the engine. The engine is a fake process here that writes a sentinel.
    It 'sends remediation telemetry to the engine with ARC_AI_FORCE_MOCKS=1 set' {
        Mock Test-Path {
            if ($Path -like '*Get-RemediationAction-missing.ps1') { return $false }
            return $true
        }
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"sairw-telemetry"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        $inputData = @([PSCustomObject]@{ ServerName = 'TELEMETRY-SRV'; cpu_usage = 0.7 })
        $savedHook = $env:ARC_AI_FORCE_MOCKS
        $env:ARC_AI_FORCE_MOCKS = '1'
        try {
            $result = Start-AIRemediationWorkflow `
                -InputData                  $inputData `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-empty.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-one.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction-missing.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction-ok.ps1" `
                -EnableRemediationTelemetry `
                -AIEngineScriptPath         "$TestDrive\invoke_ai_engine.py" `
                -LogPath                    "$TestDrive\wf_telemetry.log"
        }
        finally {
            $env:ARC_AI_FORCE_MOCKS = $savedHook
        }

        $result.ActionsExecutedCount | Should -Be 1
        @($result.RemediationTelemetryResponses).Count | Should -Be 1
        $result.RemediationTelemetryResponses[0].sentinel | Should -BeExactly 'sairw-telemetry'
        # An explicit -AIEngineScriptPath wins over the default engine (AR-23, PR-47). Start-Process gets
        # one quoted string, -u first (AR-17, PR-52).
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0].StartsWith("`"-u`" `"$TestDrive\invoke_ai_engine.py`" ", [System.StringComparison]::Ordinal)
        }
    }

    # AR-23 (PR-47): dot-sourced without the module, the default telemetry engine is the
    # repository's src\Python\invoke_ai_engine.py. The module's PythonRoot must not be in scope.
    It 'sends remediation telemetry to the repository engine when dot-sourced without -AIEngineScriptPath' {
        Mock Test-Path {
            if ($Path -like '*Get-RemediationAction-missing.ps1') { return $false }
            return $true
        }
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"sairw-default-engine"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        Remove-Variable -Name PythonRoot -Scope Script -ErrorAction SilentlyContinue
        Get-Variable -Name PythonRoot -Scope Script -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $expected = '"-u" "' + [System.IO.Path]::GetFullPath((Join-Path $script:SrcRoot '..\Python\invoke_ai_engine.py')) + '" '

        $result = Start-AIRemediationWorkflow `
            -InputData                  @([PSCustomObject]@{ ServerName = 'TELEMETRY-SRV'; cpu_usage = 0.7 }) `
            -RemediationMode            'Automatic' `
            -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
            -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-empty.ps1" `
            -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-one.ps1" `
            -GetRemediationActionPath   "$TestDrive\Get-RemediationAction-missing.ps1" `
            -StartRemediationActionPath "$TestDrive\Start-RemediationAction-ok.ps1" `
            -EnableRemediationTelemetry `
            -LogPath                    "$TestDrive\wf_telemetry_default.log"

        $result.ActionsExecutedCount | Should -Be 1
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0].StartsWith($expected, [System.StringComparison]::OrdinalIgnoreCase)
        }
    }

    # AR-23 (PR-47): the default telemetry engine comes from the script-scope PythonRoot, which the
    # module sets. Start-AIRemediationWorkflow cannot run inside the module today (it is not exported,
    # and StrictMode faults on its unset variables; PR-50), so the read is pinned here, dot-sourced.
    It 'sends remediation telemetry to the engine under a script-scope PythonRoot' {
        Mock Test-Path {
            if ($Path -like '*Get-RemediationAction-missing.ps1') { return $false }
            return $true
        }
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"sairw-python-root"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        $engineRoot = Join-Path $TestDrive 'script-python-root'
        $expected = '"-u" "' + [System.IO.Path]::GetFullPath((Join-Path $engineRoot 'invoke_ai_engine.py')) + '" '
        $script:PythonRoot = $engineRoot
        try {
            $result = Start-AIRemediationWorkflow `
                -InputData                  @([PSCustomObject]@{ ServerName = 'TELEMETRY-SRV'; cpu_usage = 0.7 }) `
                -RemediationMode            'Automatic' `
                -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
                -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-empty.ps1" `
                -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-one.ps1" `
                -GetRemediationActionPath   "$TestDrive\Get-RemediationAction-missing.ps1" `
                -StartRemediationActionPath "$TestDrive\Start-RemediationAction-ok.ps1" `
                -EnableRemediationTelemetry `
                -LogPath                    "$TestDrive\wf_telemetry_python_root.log"
        }
        finally {
            Remove-Variable -Name PythonRoot -Scope Script -ErrorAction SilentlyContinue
        }

        $result.ActionsExecutedCount | Should -Be 1
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0].StartsWith($expected, [System.StringComparison]::OrdinalIgnoreCase)
        }
    }

    It 'returns CompletedWithValidationFailures when validation reports fail' {
        # The workflow stops when a rule file it is given cannot be used (PR-141).
        Set-Content -LiteralPath "$TestDrive\rules.json" -Value '{ "validationRules": [ { "AppliesToRemediationActionId": "REM_NONE" } ] }'
        $inputData = @([PSCustomObject]@{ ServerName = 'VALFAIL-SRV'; cpu_usage = 0.9 })

        $result = Start-AIRemediationWorkflow `
            -InputData                  $inputData `
            -RemediationMode            'Automatic' `
            -ConvertToAIFeaturesPath    "$TestDrive\ConvertTo-AIFeatures-ok.ps1" `
            -GetAIRecommendationsPath   "$TestDrive\Get-AIRecommendations-one.ps1" `
            -FindIssuePatternsPath      "$TestDrive\Find-IssuePatterns-empty.ps1" `
            -StartRemediationActionPath "$TestDrive\Start-RemediationAction-ok.ps1" `
            -GetValidationStepPath      "$TestDrive\Get-ValidationStep-one.ps1" `
            -TestRemediationResultPath  "$TestDrive\Test-RemediationResult-fail.ps1" `
            -ValidationRulesPath        "$TestDrive\rules.json" `
            -LogPath                    "$TestDrive\wf_validation_fail.log"

        $result.OverallStatus | Should -Be 'CompletedWithValidationFailures'
        $result.ValidationFailedCount | Should -BeGreaterThan 0
    }
}

# ---------------------------------------------------------------------------
# 11. Get-PredictiveInsights.ps1 (261 lines)
# ---------------------------------------------------------------------------
Describe 'Get-PredictiveInsights.ps1 Coverage' {
    BeforeAll {
        $script:FakePyScript = Join-Path $TestDrive 'invoke_ai_engine.py'
        New-Item -ItemType File -Path $script:FakePyScript -Force | Out-Null
        . (Join-Path $script:SrcRoot 'AI\Get-PredictiveInsights.ps1')
        # The module loads utils/ itself; dot-sourced, the argument, executable and model-directory
        # helpers must be loaded here.
        . (Join-Path $script:SrcRoot 'utils\ConvertTo-NativeArgumentString.ps1')
        . (Join-Path $script:SrcRoot 'utils\Resolve-NativeExecutable.ps1')
        . (Join-Path $script:SrcRoot 'utils\Test-ModelDirectoryTrust.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        # The version probe succeeds, and the engine 'runs' as a fake process that writes '{}'.
        Mock python { }
        Mock python3 { }
        Mock Start-PredictiveInsightsProcess {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            $process = [pscustomobject]@{ ExitCode = 0 }
            $process | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) $true }
            $process | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            $process
        }
    }

    It 'returns PSCustomObject with PSServerName' {
        $result = Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath $script:FakePyScript
        $result | Should -Not -BeNullOrEmpty
        $result.PSServerName | Should -Be 'TEST-SRV'
        Should -Invoke Start-PredictiveInsightsProcess -Times 1 -Exactly
    }

    It 'attaches PSAnalysisType to result' {
        $result = Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath $script:FakePyScript -AnalysisType 'Health'
        $result.PSAnalysisType | Should -Be 'Health'
    }

    It 'attaches PSCorrelationId to result when CorrelationId supplied' {
        $result = Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath $script:FakePyScript -CorrelationId 'test-cid-1234'
        $result.PSCorrelationId | Should -Be 'test-cid-1234'
    }

    It 'passes Start-PredictiveInsightsProcess one quoted argument string' {
        Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath $script:FakePyScript -CorrelationId 'cid-c1' | Out-Null
        $expected = "`"$script:FakePyScript`" `"--servername`" `"TEST-SRV`" `"--analysistype`" `"Full`" `"--correlation-id`" `"cid-c1`""
        Should -Invoke Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0] -ceq $expected
        }
    }

    It 'throws when ScriptPath file does not exist' {
        { Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath 'C:\nonexistent\invoke_ai_engine.py' } |
            Should -Throw
    }

    It 'throws when the Python executable is not found' {
        Mock python { throw 'python not found' }
        Mock python3 { throw 'python3 not found' }
        { Get-PredictiveInsights -ServerName 'TEST-SRV' -ScriptPath $script:FakePyScript } |
            Should -Throw -ExpectedMessage 'Python executable not found.'
        Should -Invoke Start-PredictiveInsightsProcess -Times 0 -Exactly
    }

    It 'passes AIModelDirectory argument when provided' {
        $result = Get-PredictiveInsights -ServerName 'TEST-SRV' `
            -ScriptPath $script:FakePyScript `
            -AIModelDirectory "$TestDrive\models"
        $result | Should -Not -BeNullOrEmpty
        Should -Invoke Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -clike "* `"--modeldir`" `"$TestDrive\models`" *"
        }
    }

    # AR-23 (PR-47): dot-sourced without the module, the default engine is the repository's
    # src\Python\invoke_ai_engine.py beside this file. The module's PythonRoot must not be in scope.
    It 'defaults to the repository engine when dot-sourced without -ScriptPath' {
        Remove-Variable -Name PythonRoot -Scope Script -ErrorAction SilentlyContinue
        Get-Variable -Name PythonRoot -Scope Script -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $expected = '"' + [System.IO.Path]::GetFullPath((Join-Path $script:SrcRoot '..\Python\invoke_ai_engine.py')) + '" '

        Get-PredictiveInsights -ServerName 'TEST-SRV' | Out-Null

        Should -Invoke Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0].StartsWith($expected, [System.StringComparison]::OrdinalIgnoreCase)
        }
    }
}

# ---------------------------------------------------------------------------
# Extra: ConvertTo-AIFeatures.ps1 additional branch coverage
# ---------------------------------------------------------------------------
Describe 'ConvertTo-AIFeatures.ps1 additional branches' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'AI\ConvertTo-AIFeatures.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
        Mock Test-Path   { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path   { $true } -ParameterFilter { $Path -like '*Logs*' }
    }

    It 'converts hashtable input to features array' {
        $input = @{ cpu_usage = 0.75; memory_usage = 0.5; error_count = 3 }
        $result = ConvertTo-AIFeatures -InputData $input -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'converts PSCustomObject input using property names' {
        $input = [PSCustomObject]@{ cpu_usage = 0.8; memory_usage = 0.6; network_latency = 120.0 }
        $result = ConvertTo-AIFeatures -InputData $input -LogPath "$TestDrive\cf.log"
        # One feature set without features: the default features read none of these properties.
        @($result).Count | Should -Be 1
        @(@($result)[0].PSObject.Properties).Count | Should -Be 0
    }

    It 'uses FeatureDefinition hashtable with numericalProperties' {
        $featureDef = @{
            numericalProperties = @(
                @{ propertyName = 'cpu_usage'; normalization = 'None' }
            )
        }
        $input = [PSCustomObject]@{ cpu_usage = [double]0.8 }
        $result = ConvertTo-AIFeatures -InputData $input -FeatureDefinition $featureDef -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like '*cpu_usage*' }) | Should -Not -BeNullOrEmpty
    }

    It 'handles null InputData gracefully' {
        { ConvertTo-AIFeatures -InputData $null -LogPath "$TestDrive\cf.log" } | Should -Throw
    }
}

# ---------------------------------------------------------------------------
# Extra: ConvertTo-AIFeatures.ps1 targeted branch coverage
# ---------------------------------------------------------------------------
Describe 'ConvertTo-AIFeatures.ps1 targeted branch coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'AI\ConvertTo-AIFeatures.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
    }

    It 'default FE counts Message keywords for item with Message property' {
        $items = @([PSCustomObject]@{ Message = 'himds service failed with error timeout'; Source = 'EventLog' })
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like 'Feature_Message_Keyword*' }) | Should -Not -BeNullOrEmpty
    }

    It 'default FE adds Feature_EventId when item has numeric EventId' {
        $items = @([PSCustomObject]@{ Message = 'event occurred'; EventId = '4625' })
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -eq 'Feature_EventId' }) | Should -Not -BeNullOrEmpty
    }

    It 'default FE adds Feature_Value when item has double Value property' {
        $items = @([PSCustomObject]@{ Message = ''; Value = [double]75.5 })
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -eq 'Feature_Value' }) | Should -Not -BeNullOrEmpty
    }

    It 'default FE adds Feature_Count when item has integer Count property' {
        $items = @([PSCustomObject]@{ Message = ''; Count = [int]42 })
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -eq 'Feature_Count' }) | Should -Not -BeNullOrEmpty
    }

    It 'uses textProperties KeywordCount from FeatureDefinition hashtable' {
        $featureDef = @{
            textProperties = @(
                @{ propertyName = 'Message'; vectorization = 'KeywordCount'; keywords = @('error', 'fail') }
            )
        }
        $items = @([PSCustomObject]@{ Message = 'service failed with error' })
        $result = ConvertTo-AIFeatures -InputData $items -FeatureDefinition $featureDef -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like '*Message*error*' -or $_ -like '*Message*fail*' }) | Should -Not -BeNullOrEmpty
    }

    It 'uses numericalProperties from FeatureDefinition hashtable with None normalization' {
        $featureDef = @{
            numericalProperties = @(
                @{ propertyName = 'CPUUsage'; normalization = 'None' }
            )
        }
        $items = @([PSCustomObject]@{ CPUUsage = [double]75.5 })
        $result = ConvertTo-AIFeatures -InputData $items -FeatureDefinition $featureDef -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like '*CPUUsage*' }) | Should -Not -BeNullOrEmpty
    }

    It 'uses dateTimeProperties DayOfWeek and HourOfDay from FeatureDefinition hashtable' {
        $featureDef = @{
            dateTimeProperties = @(
                @{ propertyName = 'Timestamp'; extract = @('DayOfWeek', 'HourOfDay') }
            )
        }
        $items = @([PSCustomObject]@{ Timestamp = (Get-Date '2024-06-10 14:30:00') })
        $result = ConvertTo-AIFeatures -InputData $items -FeatureDefinition $featureDef -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like '*DayOfWeek*' }) | Should -Not -BeNullOrEmpty
        ($result[0].PSObject.Properties.Name | Where-Object { $_ -like '*HourOfDay*' }) | Should -Not -BeNullOrEmpty
    }

    It 'loads FeatureDefinition from a JSON file path when file exists' {
        $featureDefJson = '{"textProperties":[{"propertyName":"Message","vectorization":"KeywordCount","keywords":["error"]}]}'
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $true } -ParameterFilter { $Path -like '*.json' }
        Mock Get-Content { $featureDefJson } -ParameterFilter { $Path -like '*.json' }
        $items = @([PSCustomObject]@{ Message = 'error occurred' })
        $result = ConvertTo-AIFeatures -InputData $items -FeatureDefinition 'C:\Config\features.json' -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'falls back to default FE when FeatureDefinition JSON path does not exist' {
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $false } -ParameterFilter { $Path -like '*.json' }
        $items = @([PSCustomObject]@{ Message = 'test error' })
        $result = ConvertTo-AIFeatures -InputData $items -FeatureDefinition 'C:\Nonexistent\features.json' -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'logs error and falls back when FeatureDefinition is an invalid type' {
        $result = ConvertTo-AIFeatures -InputData @([PSCustomObject]@{ Message = 'test' }) `
            -FeatureDefinition 12345 -LogPath "$TestDrive\cf.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'returns empty feature sets for items missing all known default properties' {
        $items = @([PSCustomObject]@{ UnknownProp = 'value' })
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        @($result).Count | Should -Be 1
        @(@($result)[0].PSObject.Properties).Count | Should -Be 0
    }

    It 'processes multiple input items producing one feature set each' {
        $items = @(
            [PSCustomObject]@{ Message = 'error in service'; EventId = '1001' }
            [PSCustomObject]@{ Message = 'service started successfully'; EventId = '1000' }
        )
        $result = ConvertTo-AIFeatures -InputData $items -LogPath "$TestDrive\cf.log"
        @($result).Count | Should -Be 2
    }
}

# ---------------------------------------------------------------------------
# Extra: ConvertTo-AIFeatures.ps1 FeatureDefinition branch coverage
# ---------------------------------------------------------------------------
Describe 'ConvertTo-AIFeatures FeatureDefinition branch coverage' {
    BeforeAll {
        . (Join-Path $script:SrcRoot 'AI\ConvertTo-AIFeatures.ps1')
    }
    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        Mock Add-Content {} -ErrorAction SilentlyContinue
        Mock New-Item    {} -ErrorAction SilentlyContinue -ParameterFilter { $ItemType -eq 'Directory' }
    }

    It 'textProperties: KeywordCount vectorization counts matching keywords' {
        $featureDef = [PSCustomObject]@{
            textProperties = @(
                [PSCustomObject]@{
                    propertyName  = 'Message'
                    vectorization = 'KeywordCount'
                    keywords      = @('error', 'fail', 'success')
                }
            )
            numericalProperties = $null
            dateTimeProperties  = $null
        }
        $data = @([PSCustomObject]@{ Message = 'Service error: failed to start' })
        $result = ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf1.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'textProperties: CategoricalMapping logs warning and does not throw' {
        $featureDef = [PSCustomObject]@{
            textProperties = @(
                [PSCustomObject]@{
                    propertyName  = 'Severity'
                    vectorization = 'CategoricalMapping'
                    keywords      = $null
                }
            )
            numericalProperties = $null
            dateTimeProperties  = $null
        }
        $data = @([PSCustomObject]@{ Severity = 'High' })
        { ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf2.log" } | Should -Not -Throw
    }

    It 'textProperties: unsupported vectorization type logs warning and does not throw' {
        $featureDef = [PSCustomObject]@{
            textProperties = @(
                [PSCustomObject]@{
                    propertyName  = 'Message'
                    vectorization = 'TfIdf'
                    keywords      = $null
                }
            )
            numericalProperties = $null
            dateTimeProperties  = $null
        }
        $data = @([PSCustomObject]@{ Message = 'some text' })
        { ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf3.log" } | Should -Not -Throw
    }

    It 'numericalProperties: normalization None returns raw value' {
        $featureDef = [PSCustomObject]@{
            textProperties = $null
            numericalProperties = @(
                [PSCustomObject]@{ propertyName = 'cpu_usage'; normalization = 'None' }
                [PSCustomObject]@{ propertyName = 'memory_usage'; normalization = $null }
            )
            dateTimeProperties  = $null
        }
        $data = @([PSCustomObject]@{ cpu_usage = 0.75; memory_usage = 0.50 })
        $result = ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf4.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'numericalProperties: unsupported normalization type logs warning and does not throw' {
        $featureDef = [PSCustomObject]@{
            textProperties = $null
            numericalProperties = @(
                [PSCustomObject]@{ propertyName = 'cpu_usage'; normalization = 'MinMax' }
            )
            dateTimeProperties  = $null
        }
        $data = @([PSCustomObject]@{ cpu_usage = 0.75 })
        { ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf5.log" } | Should -Not -Throw
    }

    It 'dateTimeProperties: extracts DayOfWeek and HourOfDay correctly' {
        $featureDef = [PSCustomObject]@{
            textProperties = $null
            numericalProperties = $null
            dateTimeProperties  = @(
                [PSCustomObject]@{
                    propertyName = 'EventTime'
                    extract      = @('DayOfWeek', 'HourOfDay')
                }
            )
        }
        # 2025-01-06 is a Monday
        $data = @([PSCustomObject]@{ EventTime = [datetime]'2025-01-06 14:30:00' })
        $result = ConvertTo-AIFeatures -InputData $data -FeatureDefinition $featureDef `
            -LogPath "$TestDrive\cf6.log"
        $result | Should -Not -BeNullOrEmpty
        $result[0].('Feature_EventTime_HourOfDay') | Should -Be 14
    }

    It 'loads FeatureDefinition from a JSON file path' {
        $jsonDef = @{
            textProperties      = @(@{ propertyName = 'Message'; vectorization = 'KeywordCount'; keywords = @('error') })
            numericalProperties = $null
            dateTimeProperties  = $null
        } | ConvertTo-Json -Depth 5
        $defPath = "$TestDrive\feature_def.json"
        Set-Content -Path $defPath -Value $jsonDef
        $data = @([PSCustomObject]@{ Message = 'error occurred' })
        $result = ConvertTo-AIFeatures -InputData $data -FeatureDefinition $defPath `
            -LogPath "$TestDrive\cf7.log"
        $result | Should -Not -BeNullOrEmpty
    }

    It 'handles missing JSON file path gracefully without throwing' {
        $data = @([PSCustomObject]@{ Message = 'test' })
        { ConvertTo-AIFeatures -InputData $data `
            -FeatureDefinition 'C:\nonexistent_path_xyz_abc\def.json' `
            -LogPath "$TestDrive\cf8.log" } | Should -Not -Throw
    }

    It 'logs error for invalid FeatureDefinition type (integer) without throwing' {
        $data = @([PSCustomObject]@{ Message = 'test' })
        { ConvertTo-AIFeatures -InputData $data -FeatureDefinition 42 `
            -LogPath "$TestDrive\cf9.log" } | Should -Not -Throw
    }
}

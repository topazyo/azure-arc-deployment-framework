# tests/Powershell/unit/AIRemediationWorkflow.TwoShells.Tests.ps1
#
# The AI remediation workflow in Windows PowerShell 5.1 and in PowerShell 7, one
# child process per shell, with the module imported. W rows run
# Start-AIRemediationWorkflow with -WhatIf. F rows (features) and P rows
# (patterns) load one stage file in the module's scope and call it, because the
# workflow's summary holds only counts of them. The expected values are written
# in the rows; no row compares one shell with the other.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $operatorCases = foreach ($operator in 'GreaterThan', 'GreaterThanOrEqual', 'LessThan', 'LessThanOrEqual') {
        foreach ($shell in $shellCases) { $shell + @{ Operator = $operator } }
    }
}

Describe 'AI remediation workflow in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $module = [System.IO.Path]::GetFullPath(
            [System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell', 'AzureArcFramework.psd1'))
        $fixtures = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'fixtures'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'twoshells')
        $null = [System.IO.Directory]::CreateDirectory($work)

        $step = '"ValidationType":"ManualCheck","ValidationTarget":"t","ExpectedResult":"e","Description":"d"'
        $files = @{
            'recommend.json' = '{"rules":[{"RuleName":"R","IfCondition":{"Feature_Value":{"GreaterThan":0}},"ThenRecommend":[{"RecommendationId":"T1","Title":"t","Description":"d","Severity":"Low","Confidence":1}]}]}'
            'patterns.json'  = '{"issuePatterns":[{"IssueId":"I1","DataSignatures":[{"Property":"EventId","Operator":"Equals","Value":1}],"SuggestedRemediationId":"REM_T"}]}'
            'actions.json'   = '{"remediationRules":[{"AppliesToId":"REM_T","RemediationActionId":"REM_T","Title":"t","Description":"d","ImplementationType":"Manual","SuccessCriteria":"c"}]}'
            'none.json'      = '{"validationRules":[{"AppliesToRemediationActionId":"REM_OTHER","ValidationStepId":"S9",' + $step + '}]}'
            'one.json'       = '{"validationRules":[{"AppliesToRemediationActionId":"REM_T","ValidationStepId":"S1",' + $step + '},{"AppliesToRemediationActionId":"REM_OTHER","ValidationStepId":"S9",' + $step + '}]}'
            'two.json'       = '{"validationRules":[{"AppliesToRemediationActionId":"REM_T","ValidationStepId":"S1",' + $step + '},{"AppliesToRemediationActionId":"REM_T","ValidationStepId":"S2",' + $step + '}]}'
            'append.json'    = '{"validationRules":[{"AppliesToRemediationActionId":"REM_T","MergeBehavior":"AppendDerived","ValidationStepId":"S1",' + $step + '}]}'
        }
        foreach ($name in $files.Keys) { [System.IO.File]::WriteAllText([System.IO.Path]::Combine($work, $name), $files[$name]) }

        $scenarios = @'
param([string]$Module, [string]$Fixtures, [string]$Work)
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$($PSVersionTable.PSEdition).log")
Import-Module $Module -Force -WarningAction SilentlyContinue
$source = [System.IO.Path]::GetDirectoryName($Module)
$log = [System.IO.Path]::Combine($Work, "activity-$($PSVersionTable.PSEdition).log")

function Read-Items { param([string]$Json) @(ConvertFrom-Json -InputObject $Json | ForEach-Object { $_ }) }

function Invoke-Workflow {
    param([string]$Name, [object[]]$Items, [string]$Mode, [hashtable]$Rules)
    $summary = Start-AIRemediationWorkflow -InputData $Items -RemediationMode $Mode -WhatIf -LogPath $log @Rules
    $steps = @(foreach ($report in $summary.ValidationReports) { foreach ($result in $report.ValidationStepResults) { [string]$result.ValidationStepId } })
    [pscustomobject]@{
        Name = $Name; Status = [string]$summary.OverallStatus; Features = $summary.FeaturesGeneratedCount
        Patterns = $summary.PatternsDetected; Recommendations = $summary.RecommendationsTotalCount
        Attempted = (@(foreach ($a in $summary.RemediationsAttempted) { [string]$a.Status }) -join ','); Steps = ($steps -join ',')
    }
}

# One text per input item: name=value pairs in order. A throw becomes the text, so that it fails its own row only.
function Get-Feature {
    param([string]$Name, [object[]]$Items, [object]$Definition)
    $call = @{ InputData = $Items; LogPath = $log }
    if ($null -ne $Definition) { $call.FeatureDefinition = $Definition }
    try {
        $sets = & (Get-Module AzureArcFramework) { param($File, $Call) . $File; ConvertTo-AIFeatures @Call } ([System.IO.Path]::Combine($source, 'AI', 'ConvertTo-AIFeatures.ps1')) $call
    }
    catch { return [pscustomobject]@{ Name = $Name; Text = "threw: $($_.Exception.Message)"; Count = -1 } }
    $texts = @(foreach ($set in $sets) {
            @(foreach ($p in $set.PSObject.Properties) { "$($p.Name)=$([System.Convert]::ToString($p.Value, [cultureinfo]::InvariantCulture))" }) -join ';'
        })
    [pscustomobject]@{ Name = $Name; Text = ($texts -join '|'); Count = $texts.Count }
}

# The matches of one number rule, one digit per input item.
function Get-Match {
    param([string]$Name, [string]$Operator, [string]$Limit, [string[]]$Values)
    $file = [System.IO.Path]::Combine($Work, "rule-$($PSVersionTable.PSEdition).json")
    [System.IO.File]::WriteAllText($file, '{"issuePatterns":[{"IssueId":"X","DataSignatures":[{"Property":"V","Operator":"' + $Operator + '","Value":' + $Limit + '}]}]}')
    $digits = foreach ($value in $Values) {
        $found = & (Get-Module AzureArcFramework) { param($File, $Items, $Rule, $Log) . $File; Find-IssuePatterns -InputData $Items -IssuePatternDefinitionsPath $Rule -LogPath $Log } ([System.IO.Path]::Combine($source, 'remediation', 'Find-IssuePatterns.ps1')) (Read-Items ('{"V":' + $value + '}')) $file $log
        @($found | Where-Object { $null -ne $_ }).Count
    }
    [pscustomobject]@{ Name = $Name; Text = ($digits -join '') }
}

$documented = Read-Items ([System.IO.File]::ReadAllText([System.IO.Path]::Combine($Fixtures, 'diagnostics_pattern_sample.json')))
$documentedRules = @{
    IssuePatternDefinitionsPath = [System.IO.Path]::Combine($Fixtures, 'issue_patterns_sample.json')
    RemediationRulesPath = [System.IO.Path]::Combine($Fixtures, 'remediation_rules_sample.json')
    ValidationRulesPath = [System.IO.Path]::Combine($Fixtures, 'validation_rules_sample.json')
}
Invoke-Workflow 'W1Automatic' $documented 'Automatic' $documentedRules
Invoke-Workflow 'W1Assisted' $documented 'Assisted' $documentedRules
Get-Feature 'W1Features' $documented $null

$recommend = @{ RecommendationRulesPath = [System.IO.Path]::Combine($Work, 'recommend.json') }
Invoke-Workflow 'W2' (Read-Items '{"Value":5}') 'Assisted' $recommend
Invoke-Workflow 'W2Automatic' (Read-Items '{"Value":5}') 'Automatic' ($recommend + @{ ValidationRulesPath = [System.IO.Path]::Combine($Work, 'none.json') })
Invoke-Workflow 'W3' (Read-Items '[{"Value":5},{"Value":6}]') 'Assisted' $recommend

# Two items, each with a numeric Value, so that only the number of matching rules differs.
$pair = Read-Items '[{"EventId":1,"Value":5},{"EventId":2,"Value":5}]'
foreach ($rules in 'none', 'one', 'two', 'append') {
    Invoke-Workflow "W4$rules" $pair 'Automatic' @{
        IssuePatternDefinitionsPath = [System.IO.Path]::Combine($Work, 'patterns.json')
        RemediationRulesPath = [System.IO.Path]::Combine($Work, 'actions.json')
        ValidationRulesPath = [System.IO.Path]::Combine($Work, "$rules.json")
    }
}

Get-Feature 'F1' (Read-Items '[{"EventId":7034},{"Value":0.9},{"Count":2.5},{"Count":3},{"Value":"9","Count":3},{"Value":"0.9"},{"Count":"2.5"}]') $null
$definition = [pscustomobject]@{
    textProperties = $null
    numericalProperties = @([pscustomobject]@{ propertyName = 'Cpu'; normalization = 'None' })
    dateTimeProperties = @([pscustomobject]@{ propertyName = 'At'; extract = @('DayOfWeek', 'HourOfDay') })
}
Get-Feature 'F2' (Read-Items '{"Cpu":0.9,"At":"2026-12-28T10:15:00Z"}') $definition
Get-Feature 'F3' (Read-Items '{"Cpu":"0.9","At":1}') $definition
Get-Feature 'F4' (Read-Items '[{"At":"2026-12-28"},{"At":"2026-12-28 10:15"},{"Cpu":1}]') $definition
Get-Feature 'F5' (Read-Items '[{"Cpu":1,"At":"not a date"},{"Cpu":2,"At":"10:30"},{"Cpu":3,"At":"1.5"},{"Cpu":4,"At":"12/28/2026"},{"Cpu":5,"At":"2026-13-45"},{"Cpu":6,"At":""},{"Cpu":7},{"Cpu":8,"At":"2026-12"},{"Cpu":9,"At":"12-28-26"},{"Cpu":10,"At":"10:30 2026-12-28"},{"Cpu":11,"At":["2026-12-28"]},{"Cpu":12,"At":"2026-1-05"},{"Cpu":13,"At":"2026-12-5"},{"Cpu":14,"At":"2026/12/28"}]') $definition
$culture = [System.Threading.Thread]::CurrentThread.CurrentCulture
try {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]'th-TH'
    Get-Feature 'F6' (Read-Items '{"At":"2026-12-28 10:15"}') $definition
}
finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture }

# Per operator: a fraction that matches the limit 0.8 and one that does not, then the same for whole numbers.
$operators = @{
    GreaterThan        = '0.9', '0.8', '1', '0'
    GreaterThanOrEqual = '0.8', '0.7', '1', '0'
    LessThan           = '0.7', '0.8', '0', '1'
    LessThanOrEqual    = '0.8', '0.9', '0', '1'
}
foreach ($operator in $operators.Keys) {
    $values = $operators[$operator]
    $aroundOne = if ($operator -like 'Greater*') { '1.5', '0.5' } else { '0.5', '1.5' }
    Get-Match "P1$operator" $operator '0.8' $values[0, 1]
    Get-Match "P2$operator" $operator '0.8' $values[2, 3]
    Get-Match "P3$operator" $operator '1' $aroundOne
    Get-Match "P4$operator" $operator '0.8' ('"' + $values[0] + '"')
    Get-Match "P5$operator" $operator '"0.8"' $values[0]
}
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $both = Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{ Module = $module; Fixtures = $fixtures; Work = $work }
        foreach ($run in $both) { $script:Runs[$run.Shell] = $run }

        # Fails the row unless the child reported the shell the row names.
        function Get-Case {
            param([string]$Edition, [string]$Major, [string]$Name)
            $run = $script:Runs[$Edition]
            $run.Edition | Should -BeExactly $Edition
            ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
            $cases = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
            $cases[0]
        }
    }

    It 'W1 completes the documented example in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'W1Automatic'
        $case.Status | Should -BeExactly 'Completed'
        $case.Features | Should -Be 5
        $case.Patterns | Should -Be 1
        $case.Attempted | Should -BeExactly 'SkippedWhatIf'
        (Get-Case $Edition $Major 'W1Assisted').Status | Should -BeExactly 'Completed'
        $features = Get-Case $Edition $Major 'W1Features'
        $features.Count | Should -Be 5
        $features.Text | Should -Not -BeLike '*Feature_Count*'
    }

    It 'W2 recommends for one item in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'W2'
        $case.Status | Should -BeExactly 'Completed'
        $case.Recommendations | Should -Be 1
        $automatic = Get-Case $Edition $Major 'W2Automatic'
        $automatic.Status | Should -BeExactly 'Completed'
        $automatic.Attempted | Should -BeExactly 'SkippedWhatIf'
        $automatic.Steps | Should -BeExactly 'VAL_ManualVerify_REM_T1'
    }

    It 'W3 recommends for two items in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'W3'
        $case.Status | Should -BeExactly 'Completed'
        $case.Recommendations | Should -Be 2
    }

    It 'W4 checks an action with its one matching validation rule in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'W4one'
        $case.Steps | Should -BeExactly 'S1'
        $case.Status | Should -BeExactly 'Completed'
    }

    It 'W5 adds the derived step to one AppendDerived rule in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'W4append').Steps | Should -BeExactly 'S1,VAL_ManualVerify_REM_T'
    }

    It 'W6 derives the step without a matching rule and uses both of two rules in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'W4none').Steps | Should -BeExactly 'VAL_ManualVerify_REM_T'
        (Get-Case $Edition $Major 'W4two').Steps | Should -BeExactly 'S1,S2'
    }

    It 'F1 takes Value and Count only as numbers, fractions included, in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'F1').Text | Should -BeExactly 'Feature_EventId=7034|Feature_Value=0.9|Feature_Count=2.5|Feature_Count=3|Feature_Count=3||'
    }

    It 'F2 makes features from a JSON fraction and an ISO date in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'F2').Text | Should -BeExactly 'Feature_Cpu=0.9;Feature_At_DayOfWeek=1;Feature_At_HourOfDay=10'
    }

    It 'F3 makes no feature from a number written as text in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'F3'
        $case.Count | Should -Be 1
        $case.Text | Should -BeExactly ''
    }

    It 'F4 reads date text without the T, each item on its own, in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'F4').Text | Should -BeExactly 'Feature_At_DayOfWeek=1;Feature_At_HourOfDay=0|Feature_At_DayOfWeek=1;Feature_At_HourOfDay=10|Feature_Cpu=1'
    }

    It 'F5 makes no date feature from text that does not start with a yyyy-MM-dd date in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'F5').Text | Should -BeExactly 'Feature_Cpu=1|Feature_Cpu=2|Feature_Cpu=3|Feature_Cpu=4|Feature_Cpu=5|Feature_Cpu=6|Feature_Cpu=7|Feature_Cpu=8|Feature_Cpu=9|Feature_Cpu=10|Feature_Cpu=11|Feature_Cpu=12|Feature_Cpu=13|Feature_Cpu=14'
    }

    It 'F6 reads date text the same way under another culture in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'F6').Text | Should -BeExactly 'Feature_At_DayOfWeek=1;Feature_At_HourOfDay=10'
    }

    It 'P1 compares JSON numbers with <Operator>, fractions included, in <Edition>' -ForEach $operatorCases {
        (Get-Case $Edition $Major "P1$Operator").Text | Should -BeExactly '10'
        (Get-Case $Edition $Major "P2$Operator").Text | Should -BeExactly '10'
        (Get-Case $Edition $Major "P3$Operator").Text | Should -BeExactly '10'
    }

    It 'P2 does not compare text with <Operator> in <Edition>' -ForEach $operatorCases {
        (Get-Case $Edition $Major "P4$Operator").Text | Should -BeExactly '0'
        (Get-Case $Edition $Major "P5$Operator").Text | Should -BeExactly '0'
    }
}

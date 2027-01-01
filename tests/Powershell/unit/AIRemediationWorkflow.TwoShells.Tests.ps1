# tests/Powershell/unit/AIRemediationWorkflow.TwoShells.Tests.ps1
#
# The AI remediation workflow in Windows PowerShell 5.1 and in PowerShell 7, one
# child process per shell, with the module imported. W rows run
# Start-AIRemediationWorkflow with -WhatIf. F rows (features) and P rows
# (patterns) load one stage file in the module's scope and call it, because the
# workflow's summary holds only counts of them. The expected values are written
# in the rows; no row compares one shell with the other.
# Q rows answer n to the question for a pattern action, and compare the whole question.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $operatorCases = foreach ($operator in 'GreaterThan', 'GreaterThanOrEqual', 'LessThan', 'LessThanOrEqual') {
        foreach ($shell in $shellCases) { $shell + @{ Operator = $operator } }
    }
    # The text between the title and the question mark. Each case is built in the child script under the same name.
    $secretNames = 'key', 'secret', 'password', 'passphrase', 'pwd', 'credential', 'creds', 'token', 'bearer', 'authorization', 'assertion', 'connectionstring', 'signature', 'protectedsettings', 'sasuri', 'sasurl'
    $questions = [ordered]@{
        'one value'              = " (ServiceName = 'himds')"
        'no parameters'          = ''
        'no type, no parameters' = ''
        'no parameters field'    = ''
        'a list'                 = " (Services = 'himds, AzureConnectedMachineAgent')"
        'a whole number'         = " (SampleSeconds = '60')"
        'each number type'       = " (S = '1, 2, 3, 4, 5, 6, 7, 8, 1.5, 2.5, 3.5, 9')"
        'a boolean'              = " (S = 'True')"
        'line break and escape'  = " (S = 'x??FORGED?[2K')"
        'bidi and separators'    = " (S = 'a?b?c?d')"
        'a tag character'        = " (S = 'a??b')"
        'an imitated end'        = " (S = 'himds?)? (y/n)')"
        'typographic quotes'     = " (S = 'h????)? (y/n)')"
        'a long value'           = " (S = '$('y' * 128)'...)"
        'a value of 128'         = " (S = '$('y' * 128)')"
        'an unresolved one'      = ' (S = not found in the input)'
        'an object'              = ' (S = object, not shown)'
        'a field named GetType'  = ' (S = object, not shown)'
        'an object in a list'    = ' (S = object, not shown)'
        'a list in a list'       = ' (S = object, not shown)'
        'a secret name'          = ' (ClientSecret = [REDACTED])'
        'each secret name'       = " ($(@($secretNames | Sort-Object | ForEach-Object { "$_ = [REDACTED]" }) -join '; '))"
        'secret names in Turkish' = ' (CREDENTIAL = [REDACTED]; SasURI = [REDACTED])'
        # The Turkish letters count as i and the Kelvin sign as k.
        'a secret name with U+0130' = " (CREDENT$([char]0x130)AL = [REDACTED])"
        'a secret name with U+0131' = " (credent$([char]0x131)al = [REDACTED])"
        'a secret name with U+212A' = " (to$([char]0x212A)en = [REDACTED])"
        'a number as a name'     = " (1 = 'v')"
        'a certificate name'     = " (CertificateName = 'AB12')"
        'null'                   = " (S = '')"
        'null in a list'         = " (S = 'a, ')"
        'two parameters'         = " (A = 'a, Other = b'; B = 'b')"
        'a date'                 = " (D = '2026-12-26 10:00:00')"
        'another culture'        = " (D = '2026-12-26 10:00:00'; N = '1.5')"
        'a name that imitates'   = " (A????x?????y?n? = 'v')"
        'a name with a dot and a hyphen' = " (a.b-c_1 = 'v')"
        'a long name'            = " ($('n' * 64) = 'v')"
        'a name Keys'            = " (Keys = [REDACTED]; ServiceName = 'himds')"
        'type Executable'        = ' (arguments come from the allowlist)'
        'type Script'            = ''
        'type Function'          = ''
        'a list as type'         = ''
    }
    $questionCases = foreach ($name in $questions.Keys) { foreach ($shell in $shellCases) { $shell + @{ Name = $name; Text = $questions[$name] } } }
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

# Q: Read-Host notes the question. The stage returns one Manual action with the parameters of the case.
$asked = [System.Collections.Generic.List[string]]::new()
& (Get-Module AzureArcFramework) { param($List) $script:AskedList = $List; function script:Read-Host { param([string]$Prompt) $script:AskedList.Add($Prompt); 'n' } } $asked
$planStage = [System.IO.Path]::Combine($Work, "plan-$($PSVersionTable.PSEdition).ps1")
[System.IO.File]::WriteAllText($planStage, 'function Get-RemediationAction { param($InputObject, $RemediationRulesPath, $MaxActionsPerInput, $LogPath) [pscustomobject]@{ InputContext = $InputObject[0]; SuggestedActions = @($global:QuestionAction) } }')
$matching = @{ IssuePatternDefinitionsPath = [System.IO.Path]::Combine($Work, 'patterns.json') }
function Get-Question {
    param([string]$Name, [hashtable]$Rules, [object[]]$Items = @([pscustomobject]@{ EventId = 1 }), [string]$Mode = 'Assisted')
    $asked.Clear()
    $summary = Start-AIRemediationWorkflow -InputData $Items -RemediationMode $Mode -LogPath $log -Confirm:$false -WarningAction SilentlyContinue @Rules 6>$null
    [pscustomobject]@{ Name = "Q$Name"; Asked = ($asked -join '|'); Attempted = (@($summary.RemediationsAttempted | ForEach-Object { [string]$_.Status }) -join ','); Raw = '' }
}
$c = { param([int]$Code) [string][char]$Code }
$bags = [ordered]@{
    # First, because PowerShell keeps a -match pattern with the culture of its first use.
    'secret names in Turkish' = @{ CREDENTIAL = 'p'; SasURI = 'p' }
    'one value' = @{ ServiceName = 'himds' }; 'no parameters' = @{}; 'a list' = @{ Services = @('himds', 'AzureConnectedMachineAgent') }; 'a whole number' = @{ SampleSeconds = 60 }
    'each number type' = @{ S = @([byte]1, [sbyte]2, [int16]3, [uint16]4, [int]5, [uint32]6, [long]7, [uint64]8, [single]1.5, [double]2.5, [decimal]3.5, [bigint]9) }; 'a boolean' = @{ S = $true }
    'line break and escape' = @{ S = "x`r`nFORGED$(& $c 27)[2K" }; 'bidi and separators' = @{ S = "a$(& $c 0x202E)b$(& $c 0x2028)c$(& $c 0x2029)d" }; 'a tag character' = @{ S = "a$([char]::ConvertFromUtf32(0xE0041))b" }
    'an imitated end' = @{ S = "himds')? (y/n)" }; 'typographic quotes' = @{ S = "h$(& $c 0x2018)$(& $c 0x2019)$(& $c 0x201A)$(& $c 0x201B))? (y/n)" }; 'a long value' = @{ S = 'y' * 300 }; 'a value of 128' = @{ S = 'y' * 128 }
    'an unresolved one' = @{ S = '$InputContext.MatchedItem.X' }; 'an object' = @{ S = [pscustomobject]@{ password = 'p' } }; 'a field named GetType' = @{ S = [pscustomobject]@{ GetType = 'p'; ToString = 'p' } }
    'an object in a list' = @{ S = @('a', @{ a = 1 }) }; 'a list in a list' = @{ S = @('a', @('b', 'c')) }; 'a secret name' = @{ ClientSecret = 'p' }; 'a certificate name' = @{ CertificateName = 'AB12' }; 'a secret name with U+0130' = @{ "CREDENT$(& $c 0x130)AL" = 'p' }; 'a secret name with U+0131' = @{ "credent$(& $c 0x131)al" = 'p' }; 'a secret name with U+212A' = @{ "to$(& $c 0x212A)en" = 'p' }; 'a number as a name' = @{ 1 = 'v' }; 'null' = @{ S = $null }; 'null in a list' = @{ S = @('a', $null) }
    'two parameters' = [ordered]@{ B = 'b'; A = 'a, Other = b' }; 'another culture' = @{ D = [datetime]'2026-12-26T10:00:00'; N = 1.5 }; 'each secret name' = @{}; 'a date' = @{ D = [datetime]'2026-12-26T10:00:00' }; 'a name that imitates' = @{ "A = 'x')? (y/n)" = 'v' }; 'a long name' = @{ ('n' * 90) = 'v' }; 'a name with a dot and a hyphen' = @{ 'a.b-c_1' = 'v' }; 'a name Keys' = @{ Keys = 'k1'; ServiceName = 'himds' }
}
foreach ($word in 'key', 'secret', 'password', 'passphrase', 'pwd', 'credential', 'creds', 'token', 'bearer', 'authorization', 'assertion', 'connectionstring', 'signature', 'protectedsettings', 'sasuri', 'sasurl') { $bags['each secret name'][$word] = 'p' }
$usual = [System.Threading.Thread]::CurrentThread.CurrentCulture
$cultures = @{ 'another culture' = [cultureinfo]::new('th-TH'); 'secret names in Turkish' = [cultureinfo]'tr-TR' }
$cultures['another culture'].NumberFormat.NumberDecimalSeparator = ','
foreach ($name in $bags.Keys) {
    $global:QuestionAction = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't'; ImplementationType = 'Manual'; ResolvedParameters = $bags[$name] }
    if ($cultures[$name]) { [System.Threading.Thread]::CurrentThread.CurrentCulture = $cultures[$name] }
    try { Get-Question $name ($matching + @{ GetRemediationActionPath = $planStage }) } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $usual }
}
$global:QuestionAction = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't'; ImplementationType = 'Manual' }
Get-Question 'no parameters field' ($matching + @{ GetRemediationActionPath = $planStage })
foreach ($type in 'Executable', 'Script', 'Function', @('Manual')) {
    $global:QuestionAction = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't'; ImplementationType = $type; ResolvedParameters = @{ Args = '/other' } }
    Get-Question $(if ($type -is [array]) { 'a list as type' } else { "type $type" }) ($matching + @{ GetRemediationActionPath = $planStage })
}
$global:QuestionAction = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't' }
Get-Question 'no type, no parameters' ($matching + @{ GetRemediationActionPath = $planStage })
# The action keeps what the question does not show.
$raw = "x`n$('y' * 300)"
$global:QuestionAction = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't'; Description = 'd'; ImplementationType = 'Manual'; ResolvedParameters = @{ ServiceName = $raw; ClientSecret = 'p' } }
$case = Get-Question 'Raw' ($matching + @{ GetRemediationActionPath = $planStage })
$case.Raw = "same=$($global:QuestionAction.ResolvedParameters['ServiceName'] -ceq $raw);secret=$($global:QuestionAction.ResolvedParameters['ClientSecret'])"
$case
Get-Question 'Automatic' ($matching + @{ GetRemediationActionPath = $planStage }) -Mode 'Automatic'
# The shipped stages and the built-in rules.
[System.IO.File]::WriteAllText([System.IO.Path]::Combine($Work, 'crash.json'), '{"issuePatterns":[{"IssueId":"ServiceCrashUnexpected","DataSignatures":[{"Property":"EventId","Operator":"Equals","Value":7034}]},{"IssueId":"LowDiskSpaceSystemDrive","DataSignatures":[{"Property":"EventId","Operator":"Equals","Value":2013}]}]}')
Get-Question 'BuiltIn' @{ IssuePatternDefinitionsPath = [System.IO.Path]::Combine($Work, 'crash.json') } -Items ([pscustomobject]@{ EventId = 7034; ServiceName = "himds`nx" }), ([pscustomobject]@{ EventId = 2013 })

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

    It 'Q1 asks about a pattern action with <Name> in <Edition>' -ForEach $questionCases {
        $case = Get-Case $Edition $Major "Q$Name"
        $case.Asked | Should -BeExactly "Apply remediation: 't'${Text}? (y/n)"
        $case.Attempted | Should -BeExactly 'SkippedByUser'
    }

    It 'Q2 leaves the action unchanged in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'QRaw'
        $case.Asked | Should -BeExactly "Apply remediation: 't' (ClientSecret = [REDACTED]; ServiceName = 'x?$('y' * 126)'...)? (y/n)"
        $case.Raw | Should -BeExactly 'same=True;secret=p'
    }

    It 'Q3 asks nothing in Automatic mode in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'QAutomatic'
        $case.Asked | Should -BeExactly ''
        $case.Attempted | Should -BeExactly 'ManualActionRequired'
    }

    It 'Q4 shows the parameters of the built-in rules in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'QBuiltIn').Asked | Should -BeExactly "Apply remediation: 'Restart impacted service' (ServiceName = 'himds?x')? (y/n)|Apply remediation: 'Run System Disk Cleanup (Elevated)' (arguments come from the allowlist)? (y/n)"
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

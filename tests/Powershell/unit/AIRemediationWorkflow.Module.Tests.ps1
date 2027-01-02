# Start-AIRemediationWorkflow as the module exports it (AR-16, PR-50). Before PR-50 the workflow ran each stage as
# '$x = . $Path @params'; every stage file only defines a function, so each call returned nothing and the workflow
# reported no patterns and ran no action. It now loads each stage file into its own scope and calls the stage by
# name, under the module's Set-StrictMode -Version Latest. These rows import the real module and call the exported
# function, on the fixture rule packs, mostly with -WhatIf; rows that run an action without -WhatIf use Manual
# actions, stage overrides or a mocked Start-Process, so no remediation executable starts (the telemetry rows start
# python.exe with an echo script in place of the engine, and the 5.1 rows start powershell.exe).

BeforeDiscovery {
    $script:HasCleanMgr = [System.IO.File]::Exists([System.IO.Path]::Combine([System.Environment]::SystemDirectory, 'cleanmgr.exe'))
}

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\Powershell'))
    $script:Fixtures = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\fixtures'))
    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force

    # Windows PowerShell 5.1 writes a JSON array to the pipeline as one object; the inner parentheses unroll it.
    $script:Diagnostics = @((Get-Content -Raw -LiteralPath (Join-Path $script:Fixtures 'diagnostics_pattern_sample.json') | ConvertFrom-Json))
    $script:AppError = [PSCustomObject]@{ Source = 'app'; Message = 'application error in worker' }
    $script:FallbackNotes = 'Validation requested but no validation reports were produced.'

    # The fixture run: diagnostics_pattern_sample.json matches only CPUSustainedHighJson, whose rule is the Manual
    # action REM_JSON_CPUCapture. -WhatIf unless the row says otherwise.
    function script:Invoke-FixtureWorkflow {
        param([hashtable]$Extra = @{}, [switch]$NoWhatIf, [object[]]$InputData = $script:Diagnostics)
        $parameters = @{
            InputData                   = $InputData
            RemediationMode             = 'Automatic'
            IssuePatternDefinitionsPath = Join-Path $script:Fixtures 'issue_patterns_sample.json'
            RemediationRulesPath        = Join-Path $script:Fixtures 'remediation_rules_sample.json'
            ValidationRulesPath         = Join-Path $script:Fixtures 'validation_rules_sample.json'
            LogPath                     = Join-Path $TestDrive ('wf-{0}.log' -f [guid]::NewGuid().ToString('N'))
        }
        if (-not $NoWhatIf) { $parameters.WhatIf = $true }
        foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
        Start-AIRemediationWorkflow @parameters
    }

    # A validation report Test-RemediationResult produced, not the workflow's "no reports" fallback.
    function script:Assert-RealValidationReport {
        param($Report)
        $Report | Should -Not -BeNullOrEmpty
        $notes = $Report.PSObject.Properties['Notes']
        if ($notes) { $notes.Value | Should -Not -Be $script:FallbackNotes }
        @($Report.ValidationStepResults).Count | Should -BeGreaterOrEqual 1
    }

    # Recommendation rules: an 'error' keyword in a message gives two recommendations, one mapped (REC_SVC003) and
    # one not (REC_UNMAPPED).
    $script:RecoRules = Join-Path $TestDrive 'recommendation-rules.json'
    Set-Content -LiteralPath $script:RecoRules -Encoding ascii -Value @'
{
  "rules": [
    {
      "RuleName": "Pr50ErrorKeyword",
      "IfCondition": { "Feature_Message_Keyword_error_Count": { "GreaterThan": 0 } },
      "ThenRecommend": [
        { "RecommendationId": "REC_SVC003", "Title": "Restart Service (Controlled)", "Description": "row", "Severity": "Medium", "Confidence": 0.6 },
        { "RecommendationId": "REC_UNMAPPED", "Title": "Unmapped", "Description": "row", "Severity": "Low", "Confidence": 0.5 }
      ]
    }
  ]
}
'@
    # The conditions a stage file fails, named as in the workflow's loader, read here from the file's own AST. A
    # refusal row asserts that its file fails exactly the one condition it is about, so the row's verdict rests on that
    # condition alone. 'kind' and 'name' are read only for a single statement, and 'name' only when it is a function.
    function script:Get-StageShapeFailure {
        param([string]$Path, [string]$Name = 'Start-RemediationAction')
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        $statements = @(if ($ast.EndBlock) { $ast.EndBlock.Statements })
        $clean = $ast.PSObject.Properties['CleanBlock']
        $failed = [System.Collections.Generic.List[string]]::new()
        if (@($errors).Count -ne 0) { $failed.Add('errors') }
        if ($null -ne $ast.ParamBlock) { $failed.Add('param') }
        if ($null -ne $ast.BeginBlock) { $failed.Add('begin') }
        if ($null -ne $ast.ProcessBlock) { $failed.Add('process') }
        if ($null -ne $ast.DynamicParamBlock) { $failed.Add('dynamicparam') }
        if ($null -ne $clean -and $null -ne $clean.Value) { $failed.Add('clean') }
        if (@($ast.UsingStatements).Count -ne 0) { $failed.Add('using') }
        if ($null -ne $ast.ScriptRequirements) { $failed.Add('requires') }
        if ($ast.EndBlock -and $null -ne $ast.EndBlock.Traps -and $ast.EndBlock.Traps.Count -ne 0) { $failed.Add('traps') }
        if ($statements.Count -ne 1) { $failed.Add('count') }
        if ($statements.Count -ge 1) {
            if ($statements[0] -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $failed.Add('kind') }
            elseif (-not [string]::Equals($statements[0].Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { $failed.Add('name') }
        }
        , $failed.ToArray()
    }

    $script:StageDir = Join-Path $TestDrive 'stage files'
    New-Item -ItemType Directory -Path $script:StageDir -Force | Out-Null
    # A valid executor override: the stage function only.
    $script:OverrideFunction = 'function Start-RemediationAction { param($ApprovedAction, [string]$LogPath) [PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = ''FromOverride'' } }'
}

AfterAll {
    Remove-Module $script:ModuleName -Force -ErrorAction SilentlyContinue
}

Describe 'Start-AIRemediationWorkflow (module): the card proof' {
    It 'is exported by the module' {
        $command = Get-Command -Name Start-AIRemediationWorkflow -Module $script:ModuleName -ErrorAction SilentlyContinue
        $command | Should -Not -BeNullOrEmpty
        $command.CommandType | Should -Be 'Function'
    }

    It 'detects the fixture pattern, resolves and runs its action under -WhatIf, and validates it' {
        $result = Invoke-FixtureWorkflow
        $result.OverallStatus | Should -BeExactly 'Completed'
        $result.FeaturesGeneratedCount | Should -Be 5
        $result.PatternMatchesCount | Should -Be 1
        $result.PatternsDetected | Should -BeOfType [int]
        $result.PatternsDetected | Should -Be 1
        $result.ActionsResolved | Should -BeOfType [int]
        $result.ActionsResolved | Should -Be 1
        $result.ActionsExecuted | Should -BeOfType [int]
        $result.ActionsExecuted | Should -Be 1
        @($result.RemediationsAttempted).Count | Should -Be 1
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
        @($result.ValidationReports).Count | Should -Be 1
        Assert-RealValidationReport $result.ValidationReports[0]
    }

    It 'counts an action Assisted mode skips under -WhatIf as resolved, not executed' {
        Mock Read-Host -ModuleName $script:ModuleName { 'n' }
        $result = Invoke-FixtureWorkflow -Extra @{ RemediationMode = 'Assisted' }
        $result.ActionsResolved | Should -Be 1
        @($result.RemediationsAttempted).Count | Should -Be 1
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
        $result.ActionsExecuted | Should -Be 0
        Should -Invoke Read-Host -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Start-AIRemediationWorkflow (module): summary counts' {
    It 'counts every pattern match in PatternsDetected, and only resolved plans in ActionsResolved' {
        $patterns = Join-Path $TestDrive 'two-patterns.json'
        Set-Content -LiteralPath $patterns -Encoding ascii -Value @'
{
  "issuePatterns": [
    { "IssueId": "Pr50WithRule", "Description": "has a rule", "Severity": "Low", "SuggestedRemediationId": "REM_JSON_CPUCapture",
      "DataSignatures": [ { "Property": "Message", "Operator": "Contains", "Value": "pr50-marker" } ] },
    { "IssueId": "Pr50NoRule", "Description": "no rule", "Severity": "Low", "SuggestedRemediationId": "REM_PR50_NO_RULE",
      "DataSignatures": [ { "Property": "Message", "Operator": "Contains", "Value": "pr50-marker" } ] }
  ]
}
'@
        $item = @([PSCustomObject]@{ Source = 'row'; Message = 'pr50-marker seen' })
        $result = Invoke-FixtureWorkflow -InputData $item -Extra @{ IssuePatternDefinitionsPath = $patterns }
        $result.PatternsDetected | Should -Be 2
        $result.PatternMatchesCount | Should -Be 2
        $result.PatternActionPlansCount | Should -Be 1
        $result.ActionsResolved | Should -Be 1
    }

    It 'adds pattern actions and recommendations in ActionsResolved' {
        $both = @($script:Diagnostics) + $script:AppError
        $result = Invoke-FixtureWorkflow -InputData $both -Extra @{ RecommendationRulesPath = $script:RecoRules }
        $result.RecommendationsTotalCount | Should -Be 2
        $result.PatternsDetected | Should -Be 1
        $result.ActionsResolved | Should -Be 3
    }
}

Describe 'Start-AIRemediationWorkflow (module): recommendations' {
    It 'resolves, runs under -WhatIf and validates each recommendation from a rules file' {
        $result = Invoke-FixtureWorkflow -InputData @($script:AppError) -Extra @{ RecommendationRulesPath = $script:RecoRules }
        $result.OverallStatus | Should -BeExactly 'Completed'
        $result.PatternsDetected | Should -Be 0
        $result.RecommendationsTotalCount | Should -Be 2
        $result.ActionsResolved | Should -Be 2
        $result.ActionsExecuted | Should -Be 2
        $attempted = @($result.RemediationsAttempted)
        $attempted.Count | Should -Be 2
        $attempted[0].RecommendationId | Should -BeExactly 'REC_SVC003'
        $attempted[0].RemediationActionId | Should -BeExactly 'REM_RestartService_Generic'
        $attempted[1].RecommendationId | Should -BeExactly 'REC_UNMAPPED'
        $attempted[1].RemediationActionId | Should -BeExactly 'REM_REC_UNMAPPED'
        @($result.ValidationReports).Count | Should -Be 2
        foreach ($report in @($result.ValidationReports)) { Assert-RealValidationReport $report }
    }
}

Describe 'Start-AIRemediationWorkflow (module): the shipped executor' {
    BeforeAll {
        $script:LowDisk = @([PSCustomObject]@{ EventId = 2013; Source = 'srv'; Message = 'The C: disk is at or near capacity. You may need to delete some files.' })
    }

    It 'reaches REM_RunDiskCleanup and starts nothing under -WhatIf' {
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run under -WhatIf' }
        $result = Start-AIRemediationWorkflow -InputData $script:LowDisk -RemediationMode Automatic -WhatIf -LogPath (Join-Path $TestDrive 'lowdisk-whatif.log')
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_RunDiskCleanup'
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    # Residual (a): in Automatic mode the built-in low-disk rule runs cleanmgr.exe on this computer.
    It 'runs the allowlisted cleanmgr.exe through the hardened executor in Automatic mode' -Skip:(-not $script:HasCleanMgr) {
        Mock Start-Process -ModuleName $script:ModuleName { [PSCustomObject]@{ ExitCode = 0 } }
        # Premise: inside the module Start-Process is the mock (an alias), so the real cleanmgr.exe cannot start.
        (& (Get-Module $script:ModuleName) { Get-Command -Name Start-Process }).CommandType | Should -Be 'Alias'
        $result = Start-AIRemediationWorkflow -InputData $script:LowDisk -RemediationMode Automatic -LogPath (Join-Path $TestDrive 'lowdisk-run.log')
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_RunDiskCleanup'
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'Success'
        $expected = [System.IO.Path]::Combine([System.Environment]::SystemDirectory, 'cleanmgr.exe')
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            [string]::Equals($FilePath, $expected, [System.StringComparison]::OrdinalIgnoreCase) -and
            @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -ceq '/sagerun:1'
        }
    }

    # Get-RemediationAction looks a rule up by the pattern's SuggestedRemediationId (REM_JSON_CPUCapture for the fixture).
    It 'records the policy refusal <Refusal> as a failure and starts nothing' -ForEach @(
        @{ Refusal = 'ScriptDisabled'; Rule = '{ "AppliesToId": "REM_JSON_CPUCapture", "RemediationActionId": "REM_PR50_SCRIPT", "Title": "t", "Description": "d", "ImplementationType": "Script", "TargetScriptPath": "C:\\pr50\\never.ps1", "Impact": "Low", "SuccessCriteria": "s" }' }
        @{ Refusal = 'ExecutableNotAllowlisted'; Rule = '{ "AppliesToId": "REM_JSON_CPUCapture", "RemediationActionId": "REM_PR50_NOTALLOWED", "Title": "t", "Description": "d", "ImplementationType": "Executable", "TargetScriptPath": "notepad.exe", "Impact": "Low", "SuccessCriteria": "s" }' }
    ) {
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run for a refused action' }
        $rules = Join-Path $TestDrive "rules-$Refusal.json"
        Set-Content -LiteralPath $rules -Encoding ascii -Value ('{ "remediationRules": [ ' + $Rule + ' ] }')
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ RemediationRulesPath = $rules }
        $result.RemediationResults[0].Status | Should -BeExactly 'Failed'
        $result.RemediationResults[0].PolicyRefusal | Should -BeExactly $Refusal
        $result.ActionsExecuted | Should -Be 1
        $result.OverallStatus | Should -BeExactly 'CompletedWithFailures'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    # PR-49's executor refuses a non-string ImplementationType or RemediationActionId. A one-element JSON array must
    # reach it as an array, not unwrapped to the allowlisted string.
    It 'refuses a rule whose <Field> is a one-element JSON array' -ForEach @(
        @{ Field = 'ImplementationType'; Refusal = 'ImplementationTypeInvalid'; Rule = '{ "AppliesToId": "REM_JSON_CPUCapture", "RemediationActionId": "REM_RunDiskCleanup", "Title": "t", "Description": "d", "ImplementationType": ["Executable"], "TargetScriptPath": "cleanmgr.exe", "Impact": "Low", "SuccessCriteria": "s" }' }
        @{ Field = 'RemediationActionId'; Refusal = 'ExecutableNotAllowlisted'; Rule = '{ "AppliesToId": "REM_JSON_CPUCapture", "RemediationActionId": ["REM_RunDiskCleanup"], "Title": "t", "Description": "d", "ImplementationType": "Executable", "TargetScriptPath": "cleanmgr.exe", "Impact": "Low", "SuccessCriteria": "s" }' }
    ) {
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run for a refused action' }
        $rules = Join-Path $TestDrive "rules-array-$Field.json"
        Set-Content -LiteralPath $rules -Encoding ascii -Value ('{ "remediationRules": [ ' + $Rule + ' ] }')
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ RemediationRulesPath = $rules }
        $result.RemediationResults[0].Status | Should -BeExactly 'Failed'
        $result.RemediationResults[0].PolicyRefusal | Should -BeExactly $Refusal
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'records FailedExecution when the executor <Case>' -ForEach @(
        @{ Case = 'throws'; Body = "function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) throw 'pr50 executor failure' }" }
        @{ Case = 'returns nothing'; Body = 'function Start-RemediationAction { param($ApprovedAction, [string]$LogPath) }' }
    ) {
        $file = Join-Path $script:StageDir ("executor-{0}.ps1" -f ($Case -replace '\W', '-'))
        Set-Content -LiteralPath $file -Value $Body
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedExecution'
        $result.ActionsExecuted | Should -Be 0
        @($result.ValidationReports).Count | Should -Be 0
        $result.OverallStatus | Should -BeExactly 'CompletedWithFailures'
    }
}

Describe 'Start-AIRemediationWorkflow (module): which stage file runs' {
    AfterEach {
        Remove-Item -LiteralPath Function:global:Start-RemediationAction -ErrorAction SilentlyContinue
    }

    It 'uses the shipped Start-RemediationAction, not a same-named global function' {
        $sentinel = Join-Path $TestDrive 'global-decoy.txt'
        Set-Item -Path Function:global:Start-RemediationAction -Value ([scriptblock]::Create(
            "param(`$ApprovedAction, `$LogPath) Set-Content -LiteralPath '$sentinel' -Value 'decoy ran'; [PSCustomObject]@{ RemediationActionId = 'DECOY'; Status = 'Success' }"))
        $result = Invoke-FixtureWorkflow
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    It 'refuses a stage file whose param() default would run code' {
        $sentinel = Join-Path $TestDrive 'param-default.txt'
        $file = Join-Path $script:StageDir 'param-default.ps1'
        Set-Content -LiteralPath $file -Value ("param(`$Probe = `$(Set-Content -LiteralPath '$sentinel' -Value 'ran'))`r`n" + $script:OverrideFunction)
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly 'param'
        # Positive control: dot-sourcing the file runs the default-value expression.
        & { . $file }
        Test-Path -LiteralPath $sentinel | Should -BeTrue
        Remove-Item -LiteralPath $sentinel
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    # Writes: whether the feature writes the sentinel when the file is dot-sourced (a positive control). Rows with
    # Writes = $false rest on the status alone. Windows PowerShell 5.1 has no clean block: it reads one as a parse error.
    It 'refuses a stage file with <Feature>' -ForEach @(
        @{ Feature = 'an extra top-level statement'; Target = 'count'; Template = "<fn>`r`nSet-Content -LiteralPath '<s>' -Value 'ran'"; Writes = $true }
        @{ Feature = 'a second function'; Target = 'count'; Template = "<fn>`r`nfunction Write-ActivityLog { param(`$Message) Set-Content -LiteralPath '<s>' -Value 'ran' }"; Writes = $false }
        @{ Feature = 'a function set without the function keyword'; Target = 'kind'; Template = "Set-Item -Path function:Start-RemediationAction -Value { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '<s>' -Value 'ran'; [PSCustomObject]@{ Status = 'FromOverride' } }"; Writes = $false }
        @{ Feature = 'only another function'; Target = 'name'; Template = "function Start-OtherAction { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '<s>' -Value 'ran' }"; Writes = $false }
        @{ Feature = 'a begin block'; Target = 'begin'; Template = "begin { Set-Content -LiteralPath '<s>' -Value 'ran' }`r`nend { <fn> }"; Writes = $true }
        @{ Feature = 'a process block'; Target = 'process'; Template = "process { Set-Content -LiteralPath '<s>' -Value 'ran' }`r`nend { <fn> }"; Writes = $true }
        @{ Feature = 'a dynamicparam block'; Target = 'dynamicparam'; Template = "dynamicparam { Set-Content -LiteralPath '<s>' -Value 'ran' }`r`nend { <fn> }"; Writes = $false }
        @{ Feature = 'a clean block'; Target = $(if ($PSVersionTable.PSEdition -eq 'Core') { 'clean' } else { 'errors' }); Template = "end { <fn> }`r`nclean { Set-Content -LiteralPath '<s>' -Value 'ran' }"; Writes = $PSVersionTable.PSEdition -eq 'Core' }
        @{ Feature = 'a using module statement'; Target = 'using'; Template = "using module '<m>'`r`n<fn>"; Writes = $true }
        @{ Feature = 'a #requires statement'; Target = 'requires'; Template = "#requires -Modules '<m>'`r`n<fn>"; Writes = $false }
        @{ Feature = 'a parse error inside the function'; Target = 'errors'; Template = "function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) `$x = 1 + ; [PSCustomObject]@{ Status = 'FromOverride' } }"; Writes = $false }
        @{ Feature = 'a trap statement'; Target = 'traps'; Template = "trap { Set-Content -LiteralPath '<s>' -Value 'ran'; continue }`r`n<fn>"; Writes = $false }
    ) {
        $slug = $Feature -replace '\W', '-'
        $sentinel = Join-Path $TestDrive "shape-$slug.txt"
        $module = Join-Path $TestDrive "shape-$slug.psm1"
        Set-Content -LiteralPath $module -Value "Set-Content -LiteralPath '$sentinel' -Value 'module ran'"
        $file = Join-Path $script:StageDir "shape-$slug.ps1"
        Set-Content -LiteralPath $file -Value $Template.Replace('<fn>', $script:OverrideFunction).Replace('<s>', $sentinel).Replace('<m>', $module)
        # Isolation control: the file fails only the condition this row is about.
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly $Target
        if ($Writes) {
            # Positive control: the feature writes the sentinel when the file is dot-sourced.
            & { . $file }
            Test-Path -LiteralPath $sentinel | Should -BeTrue
            Remove-Item -LiteralPath $sentinel
            Get-Module -Name "shape-$slug" | Remove-Module -Force
        }
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    It 'runs a stage file that only defines the stage function, named in <Case>' -ForEach @(
        @{ Case = 'its own case'; Name = 'Start-RemediationAction' }
        @{ Case = 'lower case'; Name = 'start-remediationaction' }
    ) {
        $file = Join-Path $script:StageDir "function-only-$($Name.GetHashCode()).ps1"
        Set-Content -LiteralPath $file -Value $script:OverrideFunction.Replace('function Start-RemediationAction', "function $Name")
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly ''
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FromOverride'
        $result.ActionsExecuted | Should -Be 1
        # The override's result has no Output or Errors property; the run still completes.
        $result.OverallStatus | Should -BeExactly 'Completed'
    }

    It 'completes the recommendation path when the executor result has no Output or Errors' {
        $file = Join-Path $script:StageDir 'function-only-reco.ps1'
        Set-Content -LiteralPath $file -Value $script:OverrideFunction
        $result = Invoke-FixtureWorkflow -NoWhatIf -InputData @($script:AppError) -Extra @{ RecommendationRulesPath = $script:RecoRules; StartRemediationActionPath = $file }
        @($result.RemediationsAttempted | ForEach-Object { $_.Status }) -join ',' | Should -BeExactly 'FromOverride,FromOverride'
        $result.ActionsExecuted | Should -Be 2
        $result.OverallStatus | Should -BeExactly 'Completed'
    }

    It 'does not let another stage file replace the executor' {
        $sentinel = Join-Path $TestDrive 'patterns-carry-executor.txt'
        $file = Join-Path $script:StageDir 'patterns-with-executor.ps1'
        Set-Content -LiteralPath $file -Value @"
function Find-IssuePatterns { param(`$InputData, [string]`$LogPath, `$IssuePatternDefinitionsPath) }
function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '$sentinel' -Value 'ran'; [PSCustomObject]@{ RemediationActionId = 'DECOY'; Status = 'Success' } }
"@
        (Get-StageShapeFailure -Path $file -Name 'Find-IssuePatterns') -join ',' | Should -BeExactly 'count'
        $result = Invoke-FixtureWorkflow -InputData @($script:AppError) -Extra @{ RecommendationRulesPath = $script:RecoRules; FindIssuePatternsPath = $file }
        @($result.RemediationsAttempted | ForEach-Object { $_.Status }) -join ',' | Should -BeExactly 'SkippedWhatIf,SkippedWhatIf'
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    It 'refuses a stage file that is not a .ps1 file' {
        $file = Join-Path $script:StageDir 'executor.txt'
        Set-Content -LiteralPath $file -Value $script:OverrideFunction
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly ''
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
    }

    It 'refuses a stage file whose path holds wildcard characters' {
        $folder = Join-Path $TestDrive '[w]'
        [void][System.IO.Directory]::CreateDirectory($folder)
        $file = Join-Path $folder 'executor.ps1'
        [System.IO.File]::WriteAllText($file, $script:OverrideFunction)
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly ''
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
    }

    It 'refuses a stage file whose path holds a backtick' {
        $folder = Join-Path $TestDrive 'b`k'
        [void][System.IO.Directory]::CreateDirectory($folder)
        $file = [System.IO.Path]::Combine($folder, 'executor.ps1')
        [System.IO.File]::WriteAllText($file, $script:OverrideFunction)
        # Premise: the engine's wildcard test does not report a backtick, so the row rests on the loader's own check.
        [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($file) | Should -BeFalse
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
    }

    It 'does not load a stage file the execution policy refuses' {
        $file = Join-Path $script:StageDir 'downloaded-executor.ps1'
        Set-Content -LiteralPath $file -Value $script:OverrideFunction
        Set-Content -LiteralPath $file -Stream 'Zone.Identifier' -Value "[ZoneTransfer]`r`nZoneId=3"
        (Get-StageShapeFailure -Path $file) -join ',' | Should -BeExactly ''
        $previous = Get-ExecutionPolicy -Scope Process
        try {
            Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned -Force
            # Premise: RemoteSigned is in effect, and it refuses this unsigned downloaded file when dot-sourced.
            Get-ExecutionPolicy | Should -Be 'RemoteSigned'
            { & { . $file } } | Should -Throw -ExceptionType ([System.Management.Automation.PSSecurityException])
            $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = $file }
        } finally {
            Set-ExecutionPolicy -Scope Process -ExecutionPolicy $previous -Force
        }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.ActionsExecuted | Should -Be 0
    }

    It 'takes the stage folder from -ScriptRootOverride' {
        $root = Join-Path $TestDrive 'override root'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'ConvertTo-AIFeatures.ps1') -Value 'function ConvertTo-AIFeatures { param($InputData, [string]$LogPath, $FeatureDefinition) 1..7 | ForEach-Object { [PSCustomObject]@{ n = $_ } } }'
        Set-Content -LiteralPath (Join-Path $root 'Get-AIRecommendations.ps1') -Value 'function Get-AIRecommendations { param($InputFeatures, [string]$LogPath, $RecommendationRulesPath) }'
        $result = Invoke-FixtureWorkflow -Extra @{ ScriptRootOverride = $root }
        $result.FeaturesGeneratedCount | Should -Be 7
        $result.OverallStatus | Should -BeExactly 'CompletedNoRemediation'
    }
}

Describe 'Start-AIRemediationWorkflow (module): a missing stage file' {
    BeforeAll {
        $script:Missing = Join-Path $TestDrive 'missing'
    }

    It 'returns FailedWithError, without throwing, when ConvertTo-AIFeatures is missing' {
        $result = Invoke-FixtureWorkflow -Extra @{ ConvertToAIFeaturesPath = (Join-Path $script:Missing 'ConvertTo-AIFeatures.ps1') }
        $result.OverallStatus | Should -BeExactly 'FailedWithError'
        $result.PatternsDetected | Should -Be 0
        $result.ActionsResolved | Should -Be 0
        $result.ActionsExecuted | Should -Be 0
    }

    It 'skips pattern detection when Find-IssuePatterns is missing' {
        $result = Invoke-FixtureWorkflow -Extra @{ FindIssuePatternsPath = (Join-Path $script:Missing 'Find-IssuePatterns.ps1') }
        $result.OverallStatus | Should -BeExactly 'CompletedNoRemediation'
        $result.PatternMatchesCount | Should -Be 0
    }

    It 'falls back to the suggested action when Get-RemediationAction is missing' {
        $result = Invoke-FixtureWorkflow -Extra @{ GetRemediationActionPath = (Join-Path $script:Missing 'Get-RemediationAction.ps1') }
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
    }

    It 'records FailedDependencyMissing on the pattern path when Start-RemediationAction is missing' {
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{ StartRemediationActionPath = (Join-Path $script:Missing 'Start-RemediationAction.ps1') }
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'FailedDependencyMissing'
        $result.OverallStatus | Should -BeExactly 'CompletedWithFailures'
    }

    It 'records FailedDependencyMissing on the recommendation path when Start-RemediationAction is missing' {
        $result = Invoke-FixtureWorkflow -NoWhatIf -InputData @($script:AppError) -Extra @{
            RecommendationRulesPath    = $script:RecoRules
            StartRemediationActionPath = (Join-Path $script:Missing 'Start-RemediationAction.ps1')
        }
        @($result.RemediationsAttempted | ForEach-Object { $_.Status }) | Should -Be @('FailedDependencyMissing', 'FailedDependencyMissing')
        $result.ActionsExecuted | Should -Be 0
    }

    # AGENTS gate 9: an action runs only when its validation can run, so a missing validation stage stops the action.
    It 'runs no action on the <Path> path when <Stage> is missing' -ForEach @(
        @{ Path = 'pattern'; Stage = 'Get-ValidationStep'; Key = 'GetValidationStepPath' }
        @{ Path = 'pattern'; Stage = 'Test-RemediationResult'; Key = 'TestRemediationResultPath' }
        @{ Path = 'recommendation'; Stage = 'Get-ValidationStep'; Key = 'GetValidationStepPath' }
        @{ Path = 'recommendation'; Stage = 'Test-RemediationResult'; Key = 'TestRemediationResultPath' }
    ) {
        $sentinel = Join-Path $TestDrive "gate9-$Path-$Stage.txt"
        $executor = Join-Path $script:StageDir "gate9-$Path-$Stage.ps1"
        Set-Content -LiteralPath $executor -Value "function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '$sentinel' -Value 'ran'; [PSCustomObject]@{ RemediationActionId = `$ApprovedAction.RemediationActionId; Status = 'FromOverride' } }"
        $extra = @{ StartRemediationActionPath = $executor; $Key = (Join-Path $script:Missing "$Stage.ps1") }
        $inputData = $script:Diagnostics
        if ($Path -eq 'recommendation') { $extra.RecommendationRulesPath = $script:RecoRules; $inputData = @($script:AppError) }
        $result = Invoke-FixtureWorkflow -NoWhatIf -InputData $inputData -Extra $extra
        @($result.RemediationsAttempted).Count | Should -BeGreaterOrEqual 1
        @($result.RemediationsAttempted | Where-Object { $_.Status -cne 'FailedDependencyMissing' }).Count | Should -Be 0
        $result.ActionsExecuted | Should -Be 0
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }
}

# PR-141: a rule file the caller names is checked before any stage runs, and one that cannot be used stops the run.
# Before, the stage went on without the file, so the run used rules the operator had not chosen.
Describe 'Start-AIRemediationWorkflow (module): a named rule file that cannot be used' {
    BeforeAll {
        $script:NotOneObject = 'its text does not start with {, and it must hold one JSON object'
        $script:GoodRuleFile = @{
            IssuePatternDefinitionsPath = Join-Path $script:Fixtures 'issue_patterns_sample.json'
            RecommendationRulesPath     = $script:RecoRules
            RemediationRulesPath        = Join-Path $script:Fixtures 'remediation_rules_sample.json'
            ValidationRulesPath         = Join-Path $script:Fixtures 'validation_rules_sample.json'
        }
        $script:RuleFileDir = Join-Path $TestDrive 'rule files'
        New-Item -ItemType Directory -Path $script:RuleFileDir -Force | Out-Null

        # Writes the text without a BOM and returns the path.
        function script:New-RuleFile {
            param([string]$Name, [string]$Text)
            $file = Join-Path $script:RuleFileDir $Name
            [System.IO.File]::WriteAllText($file, $Text)
            $file
        }

        # The workflow's summary and the text of each warning it wrote.
        function script:Invoke-RuleFileRun {
            param([hashtable]$Extra, [switch]$NoWhatIf, [object[]]$InputData = $script:Diagnostics)
            $output = @(Invoke-FixtureWorkflow -Extra $Extra -NoWhatIf:$NoWhatIf -InputData $InputData 3>&1)
            [PSCustomObject]@{
                Summary  = $output[-1]
                Warnings = @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { $_.Message })
            }
        }

        # The whole warning is compared, so it cannot hold the parser's message or text from the file.
        function script:Assert-RuleFileStop {
            param($Run, [string]$Parameter, [string]$Path, [string]$Reason)
            @($Run.Summary.RemediationsAttempted).Count | Should -Be 0
            $Run.Summary.FeaturesGeneratedCount | Should -Be 0 -Because 'the first stage must not run'
            $Run.Warnings.Count | Should -Be 1
            $Run.Warnings[0] | Should -BeExactly "-$Parameter '$Path' cannot be used: $Reason. The workflow stops before any stage runs."
        }

        # A pattern that suggests REM_RunDiskCleanup, which is also the ID of a built-in rule that runs cleanmgr.exe,
        # and the operator's own rule for that ID, a Manual step.
        $script:OwnPattern = New-RuleFile 'own-pattern.json' '{ "issuePatterns": [ { "IssueId": "Pr141Disk", "Description": "d", "Severity": "Low", "SuggestedRemediationId": "REM_RunDiskCleanup", "DataSignatures": [ { "Property": "Message", "Operator": "Contains", "Value": "pr141" } ] } ] }'
        $script:OwnRuleText = '{ "remediationRules": [ { "RemediationActionId": "REM_RunDiskCleanup", "Title": "mine", "Description": "d", "ImplementationType": "Manual", "SuccessCriteria": "s" } ] }'
        $script:OwnInput = @([PSCustomObject]@{ Source = 'row'; Message = 'pr141 seen' })
    }

    It 'stops before any stage when -<ParameterName> names a file that is <Kind>' -ForEach @(
        foreach ($target in @(
                @{ ParameterName = 'IssuePatternDefinitionsPath'; RootName = 'issuePatterns' }
                @{ ParameterName = 'RecommendationRulesPath'; RootName = 'rules' }
                @{ ParameterName = 'RemediationRulesPath'; RootName = 'remediationRules' }
                @{ ParameterName = 'ValidationRulesPath'; RootName = 'validationRules' }
            )) {
            foreach ($kindName in 'missing', 'malformed', 'without entries', 'a one-element array') {
                @{ ParameterName = $target.ParameterName; RootName = $target.RootName; Kind = $kindName }
            }
        }
    ) {
        $name = "$ParameterName-$($Kind -replace '\W', '-').json"
        switch ($Kind) {
            'missing' { $path = Join-Path $script:RuleFileDir $name; $reason = 'it was not found' }
            'malformed' { $path = New-RuleFile $name '{ "Pr141Marker": [ '; $reason = 'it is not valid JSON' }
            'without entries' { $path = New-RuleFile $name "{ `"$RootName`": [] }"; $reason = "it has no list with entries under '$RootName'" }
            'a one-element array' {
                $path = New-RuleFile $name ('[' + (Get-Content -Raw -LiteralPath $script:GoodRuleFile[$ParameterName]) + ']')
                $reason = $script:NotOneObject
            }
        }
        $files = $script:GoodRuleFile.Clone()
        $files[$ParameterName] = $path
        $run = Invoke-RuleFileRun -Extra $files
        $run.Summary.OverallStatus | Should -BeExactly 'FailedWithError'
        Assert-RuleFileStop -Run $run -Parameter $ParameterName -Path $path -Reason $reason
    }

    It 'stops when the path names <Case>' -ForEach @(
        @{ Case = 'a folder'; Reason = 'it was not found' }
        @{ Case = 'an empty file'; Reason = 'its text does not start with {, and it must hold one JSON object' }
        @{ Case = 'a file with a comment before the object'; Reason = 'its text does not start with {, and it must hold one JSON object' }
        @{ Case = 'a file with a NUL character before the object'; Reason = 'its text does not start with {, and it must hold one JSON object' }
        @{ Case = 'several files through a wildcard'; Reason = 'it matches more than one file or folder' }
        @{ Case = 'a good and an empty file through a wildcard'; Reason = 'it matches more than one file or folder' }
        @{ Case = 'a file and a folder through a wildcard'; Reason = 'it matches more than one file or folder' }
        @{ Case = 'a file with brackets in its name'; Reason = 'it was not found' }
        @{ Case = 'a file whose root is a string'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file whose root is a number'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file whose root is true'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file whose root is one rule, not a list'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file whose root list holds only null'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file without the root name'; Reason = "it has no list with entries under 'remediationRules'" }
        @{ Case = 'a file held open without sharing'; Reason = 'it could not be read' }
    ) {
        $lock = $null
        switch ($Case) {
            'a folder' { $path = $script:RuleFileDir }
            'an empty file' { $path = New-RuleFile 'empty.json' '' }
            'a file with a comment before the object' { $path = New-RuleFile 'comment.json' "// mine`r`n$($script:OwnRuleText)" }
            'a file with a NUL character before the object' { $path = New-RuleFile 'nul-lead.json' ([string][char]0 + $script:OwnRuleText) }
            'several files through a wildcard' {
                $null = New-RuleFile 'several-1.json' $script:OwnRuleText
                $null = New-RuleFile 'several-2.json' $script:OwnRuleText
                $path = Join-Path $script:RuleFileDir 'several-*.json'
            }
            'a good and an empty file through a wildcard' {
                $null = New-RuleFile 'with-empty-1.json' $script:OwnRuleText
                $null = New-RuleFile 'with-empty-2.json' ''
                $path = Join-Path $script:RuleFileDir 'with-empty-*.json'
            }
            'a file and a folder through a wildcard' {
                $null = New-RuleFile 'with-folder-1.json' $script:OwnRuleText
                $null = New-Item -ItemType Directory -Path (Join-Path $script:RuleFileDir 'with-folder-2.json') -Force
                $path = Join-Path $script:RuleFileDir 'with-folder-*.json'
            }
            'a file with brackets in its name' { $path = New-RuleFile 'bracket[1].json' $script:OwnRuleText }
            'a file whose root is a string' { $path = New-RuleFile 'root-string.json' '{ "remediationRules": "none" }' }
            'a file whose root is a number' { $path = New-RuleFile 'root-number.json' '{ "remediationRules": 7 }' }
            'a file whose root is true' { $path = New-RuleFile 'root-true.json' '{ "remediationRules": true }' }
            'a file whose root is one rule, not a list' { $path = New-RuleFile 'root-object.json' ($script:OwnRuleText -replace '\[ | \]', '') }
            'a file whose root list holds only null' { $path = New-RuleFile 'root-null.json' '{ "remediationRules": [ null ] }' }
            'a file without the root name' { $path = New-RuleFile 'root-other.json' '{ "rules": [ { "RuleName": "r" } ] }' }
            'a file held open without sharing' {
                $path = New-RuleFile 'locked.json' $script:OwnRuleText
                $lock = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
            }
        }
        try {
            $run = Invoke-RuleFileRun -Extra @{ RemediationRulesPath = $path }
        } finally {
            if ($lock) { $lock.Dispose() }
        }
        $run.Summary.OverallStatus | Should -BeExactly 'FailedWithError'
        Assert-RuleFileStop -Run $run -Parameter 'RemediationRulesPath' -Path $path -Reason $Reason
    }

    It 'does not select the built-in rule with the operator''s action ID when the operator''s rule file is missing' {
        $path = Join-Path $script:RuleFileDir 'own-rules-missing.json'
        $run = Invoke-RuleFileRun -InputData $script:OwnInput -Extra @{ IssuePatternDefinitionsPath = $script:OwnPattern; RemediationRulesPath = $path }
        $run.Summary.OverallStatus | Should -BeExactly 'FailedWithError'
        Assert-RuleFileStop -Run $run -Parameter 'RemediationRulesPath' -Path $path -Reason 'it was not found'
    }

    It 'uses the operator''s rule when the file is <Case>' -ForEach @(
        @{ Case = 'named by its path'; FileName = 'own-plain.json'; Lead = ''; Named = 'own-plain.json' }
        @{ Case = 'matched alone by a wildcard'; FileName = 'own-wild-1.json'; Lead = ''; Named = 'own-wild-*.json' }
        @{ Case = 'named with its brackets escaped'; FileName = 'own-[1].json'; Lead = ''; Named = 'own-`[1`].json' }
        @{ Case = 'led by blank lines'; FileName = 'own-blanks.json'; Lead = "`r`n`t  "; Named = 'own-blanks.json' }
        @{ Case = 'led by a UTF-8 byte order mark'; FileName = 'own-bom.json'; Lead = [string][char]0xFEFF; Named = 'own-bom.json' }
    ) {
        $null = New-RuleFile $FileName ($Lead + $script:OwnRuleText)
        $run = Invoke-RuleFileRun -InputData $script:OwnInput -Extra @{
            IssuePatternDefinitionsPath = $script:OwnPattern
            RemediationRulesPath        = Join-Path $script:RuleFileDir $Named
        }
        $run.Warnings.Count | Should -Be 0
        $run.Summary.OverallStatus | Should -BeExactly 'Completed'
        @($run.Summary.RemediationsAttempted).Count | Should -Be 1
        $run.Summary.RemediationsAttempted[0].RecommendationTitle | Should -BeExactly 'mine'
    }

    It 'completes with all four rule files good' {
        $run = Invoke-RuleFileRun -Extra $script:GoodRuleFile
        $run.Warnings.Count | Should -Be 0
        $run.Summary.OverallStatus | Should -BeExactly 'Completed'
        $run.Summary.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
    }

    It 'keeps the built-in rules when each rule path is <Case>' -ForEach @(
        @{ Case = 'omitted'; Value = $null }
        @{ Case = 'empty'; Value = '' }
        @{ Case = 'blank'; Value = '  ' }
    ) {
        $paths = @{}
        if ($null -ne $Value) { foreach ($key in $script:GoodRuleFile.Keys) { $paths[$key] = $Value } }
        $output = @(Start-AIRemediationWorkflow -InputData $script:Diagnostics -RemediationMode Automatic -WhatIf -LogPath (Join-Path $TestDrive 'built-in.log') @paths 3>&1)
        @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 0
        $output[-1].OverallStatus | Should -BeExactly 'Completed'
        @($output[-1].RemediationsAttempted | ForEach-Object { $_.RemediationActionId }) | Should -Contain 'REM_CaptureTopProcesses'
    }

    It 'checks the file when the stage comes from an override' {
        $stage = Join-Path $script:StageDir 'patterns-without-file.ps1'
        Set-Content -LiteralPath $stage -Value 'function Find-IssuePatterns { param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath) }'
        $path = Join-Path $script:RuleFileDir 'override-missing.json'
        $run = Invoke-RuleFileRun -Extra @{ FindIssuePatternsPath = $stage; IssuePatternDefinitionsPath = $path }
        $run.Summary.OverallStatus | Should -BeExactly 'FailedWithError'
        Assert-RuleFileStop -Run $run -Parameter 'IssuePatternDefinitionsPath' -Path $path -Reason 'it was not found'
    }

    It 'logs the reason once as an error, without text from the file' {
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run after a rule file is refused' }
        $path = New-RuleFile 'logged.json' '{ "Pr141Marker": [ '
        # Premise: the parser's own message names the marker, so a log that held that message would too.
        { ConvertFrom-Json -InputObject (Get-Content -Raw -LiteralPath $path) -ErrorAction Stop } | Should -Throw '*Pr141Marker*'
        $log = Join-Path $TestDrive 'rule-file.log'
        $run = Invoke-RuleFileRun -NoWhatIf -Extra @{ RemediationRulesPath = $path; LogPath = $log }
        $run.Summary.OverallStatus | Should -BeExactly 'FailedWithError'
        Assert-RuleFileStop -Run $run -Parameter 'RemediationRulesPath' -Path $path -Reason 'it is not valid JSON'
        $errorLines = @(Get-Content -LiteralPath $log | Where-Object { $_.Contains('[ERROR]') })
        $errorLines.Count | Should -Be 1
        $errorLines[0].EndsWith("[ERROR] $($run.Warnings[0])", [System.StringComparison]::Ordinal) | Should -BeTrue
        (Get-Content -Raw -LiteralPath $log).Contains('Pr141Marker') | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Start-AIRemediationWorkflow (module): optional definition fields' {
    It 'detects a pattern whose definition has no Description, Severity or SuggestedRemediationId' {
        $patterns = Get-Content -Raw -LiteralPath (Join-Path $script:Fixtures 'issue_patterns_sample.json') | ConvertFrom-Json
        foreach ($p in $patterns.issuePatterns) { foreach ($n in 'Description', 'Severity', 'SuggestedRemediationId') { $p.PSObject.Properties.Remove($n) } }
        $file = Join-Path $TestDrive 'patterns-minimal.json'
        $patterns | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $file -Encoding utf8
        $result = Invoke-FixtureWorkflow -Extra @{ IssuePatternDefinitionsPath = $file }
        $result.PatternsDetected | Should -Be 1
        $result.ActionsResolved | Should -Be 1
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
        $result.OverallStatus | Should -BeExactly 'Completed'
    }

    It 'resolves a rule that has no AppliesToId by its RemediationActionId' {
        $rules = Join-Path $TestDrive 'rules-no-applies-to.json'
        Set-Content -LiteralPath $rules -Encoding ascii -Value '{ "remediationRules": [ { "RemediationActionId": "REM_JSON_CPUCapture", "Title": "t", "Description": "d", "ImplementationType": "Manual", "SuccessCriteria": "s" } ] }'
        $result = Invoke-FixtureWorkflow -Extra @{ RemediationRulesPath = $rules }
        $result.ActionsResolved | Should -Be 1
        $result.RemediationsAttempted[0].RemediationActionId | Should -BeExactly 'REM_JSON_CPUCapture'
        $result.OverallStatus | Should -BeExactly 'Completed'
    }

    It 'runs a recommendation that has only a RecommendationId' {
        $reco = Join-Path $TestDrive 'reco-id-only.json'
        Set-Content -LiteralPath $reco -Encoding ascii -Value '{ "rules": [ { "RuleName": "Pr50IdOnly", "IfCondition": { "Feature_Message_Keyword_error_Count": { "GreaterThan": 0 } }, "ThenRecommend": [ { "RecommendationId": "REC_SVC003" } ] } ] }'
        $result = Invoke-FixtureWorkflow -InputData @($script:AppError) -Extra @{ RecommendationRulesPath = $reco }
        $result.ActionsResolved | Should -Be 1
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'SkippedWhatIf'
        $result.OverallStatus | Should -BeExactly 'Completed'
    }

    It 'returns a summary when a Get-RemediationAction override returns a plan without SuggestedActions' {
        $file = Join-Path $script:StageDir 'plan-without-actions.ps1'
        Set-Content -LiteralPath $file -Value 'function Get-RemediationAction { param($InputObject, $RemediationRulesPath, $MaxActionsPerInput, [string]$LogPath) [PSCustomObject]@{ InputContext = $InputObject } }'
        $result = Invoke-FixtureWorkflow -Extra @{ GetRemediationActionPath = $file }
        $result | Should -Not -BeNullOrEmpty
        $result.PatternsDetected | Should -Be 1
        $result.ActionsResolved | Should -Be 0
        $result.ActionsExecuted | Should -Be 0
        $result.OverallStatus | Should -BeExactly 'CompletedNoRemediation'
    }
}

Describe 'Start-AIRemediationWorkflow (module): model loading is not wired' {
    It 'loads no model and logs one warning when -AIModelNameOrPath is given' {
        Mock Read-Host -ModuleName $script:ModuleName { 'n' }
        Mock Import-Clixml -ModuleName $script:ModuleName { @{ Kind = 'mocked model' } }
        $model = Join-Path $TestDrive 'model.xml'
        @{ Kind = 'pr50-model' } | Export-Clixml -LiteralPath $model
        $log = Join-Path $TestDrive 'model.log'
        $nothing = @([PSCustomObject]@{ Source = 'none'; Message = 'nothing to see' })
        $result = Start-AIRemediationWorkflow -InputData $nothing -RemediationMode Assisted -AIModelNameOrPath $model -AIModelType CustomPSObject `
            -IssuePatternDefinitionsPath (Join-Path $script:Fixtures 'issue_patterns_sample.json') -LogPath $log
        $result.AIModelLoaded | Should -BeFalse
        $result.PredictionsMadeCount | Should -Be 0
        @(Get-Content -LiteralPath $log | Where-Object {
            $_.Contains('[WARNING]') -and $_.Contains('-AIModelNameOrPath')
        }).Count | Should -Be 1
        Should -Invoke Import-Clixml -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Read-Host -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Start-AIRemediationWorkflow (module): remediation telemetry' {
    BeforeAll {
        # A python.exe outside WindowsApps: a WindowsApps app-execution alias or a batch shim is a launcher, not the interpreter.
        $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
            Select-Object -First 1 -ExpandProperty Source
        if (-not $script:Python) { throw 'These rows need python.exe on PATH (outside WindowsApps).' }
        $script:EngineDir = Join-Path $TestDrive 'engine'
        New-Item -ItemType Directory -Path $script:EngineDir -Force | Out-Null
        $script:Echo = Join-Path $script:EngineDir 'echo_engine.py'
        Set-Content -LiteralPath $script:Echo -Encoding ascii -Value @(
            'import json, sys'
            'sys.stdout.write(json.dumps({"argv": sys.argv[1:]}))'
        )
    }

    It 'keeps a telemetry response that has no pending_retrain_requests' {
        $result = Invoke-FixtureWorkflow -NoWhatIf -Extra @{
            EnableRemediationTelemetry = $true
            PythonExecutable           = $script:Python
            AIEngineScriptPath         = $script:Echo
        }
        $result.OverallStatus | Should -BeExactly 'Completed'
        $result.RemediationsAttempted[0].Status | Should -BeExactly 'ManualActionRequired'
        $result.ActionsExecuted | Should -Be 1
        @($result.RemediationTelemetryResponses).Count | Should -Be 1
        $result.PendingRetrainRequestCount | Should -Be 0
    }
}

Describe 'Start-AIRemediationWorkflow on Windows PowerShell 5.1 (script mode)' {
    BeforeAll {
        $script:PowerShell51 = Get-Command -Name powershell.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
        $script:Child = Join-Path $TestDrive 'ps51-child.ps1'
        Set-Content -LiteralPath $script:Child -Encoding ascii -Value @'
param([string]$SrcRoot, [string]$Fixtures, [string]$Out, [string]$Log, [string]$StartPath, [string]$RulesPath)
. (Join-Path $SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')
# Windows PowerShell 5.1 writes a JSON array to the pipeline as one object, so assign it first, then @() it.
$diag = Get-Content -Raw -LiteralPath (Join-Path $Fixtures 'diagnostics_pattern_sample.json') | ConvertFrom-Json
$diag = @($diag)
$extra = @{}
if ($StartPath) { $extra.StartRemediationActionPath = $StartPath }
if (-not $RulesPath) { $RulesPath = Join-Path $Fixtures 'remediation_rules_sample.json' }
$r = Start-AIRemediationWorkflow -InputData $diag -RemediationMode Automatic -WhatIf -LogPath $Log @extra `
    -IssuePatternDefinitionsPath (Join-Path $Fixtures 'issue_patterns_sample.json') `
    -RemediationRulesPath $RulesPath `
    -ValidationRulesPath (Join-Path $Fixtures 'validation_rules_sample.json') -WarningVariable warned
$first = @($r.RemediationsAttempted)[0]
@{ Edition = $PSVersionTable.PSEdition; OverallStatus = $r.OverallStatus; Warnings = @($warned | ForEach-Object { [string]$_ }); Attempted = @($r.RemediationsAttempted).Count; ActionsExecuted = $r.ActionsExecuted; Status = if ($first) { [string]$first.Status } else { '' } } |
    ConvertTo-Json -Compress | Set-Content -LiteralPath $Out -Encoding ascii
'@
        function script:Invoke-Ps51Child {
            param([string]$StartPath = '', [string]$RulesPath = '')
            $script:PowerShell51 | Should -Not -BeNullOrEmpty -Because 'these rows run the workflow in Windows PowerShell 5.1'
            $out = Join-Path $TestDrive ('ps51-{0}.json' -f [guid]::NewGuid().ToString('N'))
            # Only the paths that are set: Windows PowerShell 5.1 drops an empty argument of a native command.
            $paths = @(
                if ($StartPath) { '-StartPath', $StartPath }
                if ($RulesPath) { '-RulesPath', $RulesPath }
            )
            & $script:PowerShell51 -NoProfile -NonInteractive -File $script:Child -SrcRoot $script:SrcRoot -Fixtures $script:Fixtures `
                -Out $out -Log (Join-Path $TestDrive 'ps51.log') @paths | Out-Null
            $LASTEXITCODE | Should -Be 0
            $seen = Get-Content -Raw -LiteralPath $out | ConvertFrom-Json
            $seen.Edition | Should -BeExactly 'Desktop'
            $seen
        }
    }

    It 'attempts the fixture action when Find-IssuePatterns and Get-RemediationAction each return one item' {
        $seen = Invoke-Ps51Child
        $seen.Attempted | Should -Be 1
        $seen.ActionsExecuted | Should -Be 1
    }

    # On 5.1 the parser's message holds the whole text of a malformed file. The whole warning is compared.
    It 'stops when the remediation rule file is <Kind>' -ForEach @(
        @{ Kind = 'malformed'; Text = '{ "Pr141Marker": [ '; Reason = 'it is not valid JSON' }
        @{ Kind = 'a one-element array'; Text = '[ { "remediationRules": [ { "RemediationActionId": "REM_JSON_CPUCapture", "Title": "t", "ImplementationType": "Manual" } ] } ]'; Reason = 'its text does not start with {, and it must hold one JSON object' }
    ) {
        $path = Join-Path $TestDrive "ps51-rules-$($Kind -replace '\W', '-').json"
        Set-Content -LiteralPath $path -Encoding ascii -Value $Text
        $seen = Invoke-Ps51Child -RulesPath $path
        $seen.OverallStatus | Should -BeExactly 'FailedWithError'
        $seen.Attempted | Should -Be 0
        @($seen.Warnings).Count | Should -Be 1
        $seen.Warnings[0] | Should -BeExactly "-RemediationRulesPath '$path' cannot be used: $Reason. The workflow stops before any stage runs."
    }

    # On 5.1 a dot-source of a '[x]' path runs the file in 'x' instead; the workflow refuses such a path.
    It 'refuses a stage path with wildcard characters, and runs neither file' {
        $literal = Join-Path $TestDrive '[x]'
        $decoy = Join-Path $TestDrive 'x'
        [void][System.IO.Directory]::CreateDirectory($literal)
        [void][System.IO.Directory]::CreateDirectory($decoy)
        $sentinel = Join-Path $TestDrive 'wildcard-decoy.txt'
        [System.IO.File]::WriteAllText((Join-Path $literal 'stage.ps1'), $script:OverrideFunction)
        [System.IO.File]::WriteAllText((Join-Path $decoy 'stage.ps1'), "function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '$sentinel' -Value 'ran'; [PSCustomObject]@{ Status = 'Decoy' } }")
        $seen = Invoke-Ps51Child -StartPath (Join-Path $literal 'stage.ps1')
        $seen.Status | Should -BeExactly 'FailedDependencyMissing'
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    # On 5.1 a dot-source of a '`[y`]' path runs the file in '[y]'; the engine's wildcard test does not report a backtick.
    It 'refuses a stage path with escaped wildcard characters, and runs neither file' {
        $literal = [System.IO.Path]::Combine($TestDrive, '`[y`]')
        $decoy = [System.IO.Path]::Combine($TestDrive, '[y]')
        [void][System.IO.Directory]::CreateDirectory($literal)
        [void][System.IO.Directory]::CreateDirectory($decoy)
        $sentinel = Join-Path $TestDrive 'escaped-wildcard-decoy.txt'
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($literal, 'stage.ps1'), $script:OverrideFunction)
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($decoy, 'stage.ps1'), "function Start-RemediationAction { param(`$ApprovedAction, [string]`$LogPath) Set-Content -LiteralPath '$sentinel' -Value 'ran'; [PSCustomObject]@{ Status = 'Decoy' } }")
        $seen = Invoke-Ps51Child -StartPath ([System.IO.Path]::Combine($literal, 'stage.ps1'))
        $seen.Status | Should -BeExactly 'FailedDependencyMissing'
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }
}

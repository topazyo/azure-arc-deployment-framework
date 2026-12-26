# Remediation telemetry from Start-AIRemediationWorkflow to invoke_ai_engine.py (AR-17, AR-35; PR-52).
# Before PR-52, -u followed the script path (so the engine rejected it) and each value was wrapped in
# quotes by hand (so the payload JSON lost its quotes and split into several arguments), and the
# payload lacked the boolean 'success' that the engine's schema requires. These rows start a real
# python.exe with an argv-echo script, or small fake engines, in place of the engine.
# These rows run the workflow in script mode: the file is dot-sourced, as AI.Coverage.Tests.ps1 does
# (AIRemediationWorkflow.Module.Tests.ps1 covers the exported function).
# This file never loads ConvertTo-NativeArgumentString itself: the workflow must load it.

BeforeAll {
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    $script:RepoRoot = Join-Path $PSScriptRoot '..\..\..'
    . (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'RemediationTelemetry tests need python.exe on PATH (outside WindowsApps).' }

    # Engines live in a folder whose name has a space. The echo writes echo-ran.txt beside itself, so a
    # row can tell whether Python started at all.
    $script:EngineDir = Join-Path $TestDrive 'engine dir'
    New-Item -ItemType Directory -Path $script:EngineDir -Force | Out-Null
    $script:Echo = Join-Path $script:EngineDir 'echo_engine.py'
    $script:EchoRan = Join-Path $script:EngineDir 'echo-ran.txt'
    Set-Content -Path $script:Echo -Encoding ascii -Value @(
        'import json, os, sys'
        'open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "echo-ran.txt"), "a").close()'
        'sys.stdout.write(json.dumps({"argv0": sys.argv[0], "argv": sys.argv[1:], "orig_argv": sys.orig_argv}))'
    )
    $script:Exit2 = Join-Path $script:EngineDir 'exit2_engine.py'
    Set-Content -Path $script:Exit2 -Encoding ascii -Value @(
        'import json, sys'
        'sys.stderr.write(json.dumps({"error": "ValidationError", "message": "pr52 envelope on stderr"}))'
        'sys.exit(2)'
    )
    $script:Empty = Join-Path $script:EngineDir 'empty_engine.py'
    Set-Content -Path $script:Empty -Encoding ascii -Value 'import sys'
    $script:NotJson = Join-Path $script:EngineDir 'notjson_engine.py'
    Set-Content -Path $script:NotJson -Encoding ascii -Value 'print("not json")'

    $script:StubDir = Join-Path $TestDrive 'stubs'
    New-Item -ItemType Directory -Path $script:StubDir -Force | Out-Null
    # Stage doubles define the stage's function and nothing else: the workflow loads only such files (PR-50).
    Set-Content -Path (Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1') -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    @([PSCustomObject]@{ cpu = 0.4; memory = 0.2; error_count = 0 })
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1') -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @()
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Find-IssuePatterns-empty.ps1') -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @()
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Get-AIRecommendations-one.ps1') -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @([PSCustomObject]@{
        InputItem = $InputFeatures[0]
        Recommendations = @(
            [PSCustomObject]@{ Title = 'Restart Service'; RecommendationId = 'REC_SVC003'; Severity = 'High'; Confidence = 0.95; Description = 'Restart the failing service' }
        )
    })
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1') -Value @'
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
    # The action result comes from the calling row's $pr52Status, $pr52Output and $pr52Errors (dynamic
    # scope); action-ran.txt shows whether an action ran.
    $script:ActionRan = Join-Path $script:StubDir 'action-ran.txt'
    Set-Content -Path (Join-Path $script:StubDir 'Start-RemediationAction-row.ps1') -Value @'
function Start-RemediationAction {
    param($ApprovedAction, [string]$LogPath)
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'action-ran.txt') -Value 'ran'
    [PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = $pr52Status; Output = $pr52Output; Errors = $pr52Errors }
}
'@

    function Invoke-TelemetryWorkflow {
        param(
            [ValidateSet('pattern', 'recommendation')][string]$Site = 'pattern',
            [string]$Engine = $script:Echo,
            [string]$PythonExe = $script:Python,
            [string]$Server = 'PROBE-SRV',
            [hashtable]$Extra = @{},
            [switch]$NoTelemetry
        )
        $log = Join-Path $TestDrive ("wf-{0}.log" -f [guid]::NewGuid().ToString('N'))
        $parameters = @{
            InputData                  = @([PSCustomObject]@{ ServerName = 'INPUT-SRV'; cpu_usage = 0.7 })
            RemediationMode            = 'Automatic'
            ServerName                 = $Server
            ConvertToAIFeaturesPath    = Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1'
            GetRemediationActionPath   = Join-Path $script:StubDir 'Get-RemediationAction-missing.ps1'
            StartRemediationActionPath = Join-Path $script:StubDir 'Start-RemediationAction-row.ps1'
            PythonExecutable           = $PythonExe
            AIEngineScriptPath         = $Engine
            LogPath                    = $log
        }
        if ($Site -eq 'pattern') {
            $parameters.GetAIRecommendationsPath = Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1'
            $parameters.FindIssuePatternsPath = Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1'
        }
        else {
            $parameters.GetAIRecommendationsPath = Join-Path $script:StubDir 'Get-AIRecommendations-one.ps1'
            $parameters.FindIssuePatternsPath = Join-Path $script:StubDir 'Find-IssuePatterns-empty.ps1'
        }
        if (-not $NoTelemetry) { $parameters.EnableRemediationTelemetry = $true }
        foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
        $result = Start-AIRemediationWorkflow @parameters
        $lines = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log })
        [pscustomobject]@{ Result = $result; Log = $lines }
    }

    # The --remediationoutcomejson value the echo received, as text.
    function Get-EchoPayload {
        param($Run)
        $argv = @($Run.Result.RemediationTelemetryResponses[0].argv)
        $index = [array]::IndexOf($argv, '--remediationoutcomejson')
        $index | Should -BeGreaterOrEqual 0
        [string]$argv[$index + 1]
    }

    function Format-Argv {
        param($Argv)
        ConvertTo-Json -Compress -InputObject @(@($Argv) | ForEach-Object { [string]$_ })
    }

    function Get-LogMatchCount {
        param($Run, [string]$Text)
        @($Run.Log | Where-Object { $_.Contains($Text) }).Count
    }
}

Describe 'Start-AIRemediationWorkflow remediation telemetry' {
    BeforeEach {
        Remove-Item -LiteralPath $script:EchoRan, $script:ActionRan -ErrorAction SilentlyContinue
        $pr52Status = 'Success'
        $pr52Output = 'ok'
        $pr52Errors = ''
    }

    Context 'argv' {
        It 'starts Python with -u and gives the engine each argument as one element' {
            Get-Command -Name ConvertTo-NativeArgumentString -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            Get-Command -Name Resolve-NativeExecutable -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            Get-Command -Name Test-ModelDirectoryTrust -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            $pr52Output = 'said "done" in C:\temp\'
            $pr52Errors = "line one`r`nline two"
            $models = Join-Path $TestDrive 'models dir\'
            $config = Join-Path $TestDrive 'conf dir\ai config.json'
            $export = Join-Path $TestDrive 'export dir\retrain.json'
            $savedUnbuffered = [Environment]::GetEnvironmentVariable('PYTHONUNBUFFERED', 'Process')
            [Environment]::SetEnvironmentVariable('PYTHONUNBUFFERED', $null, 'Process')
            try {
                $run = Invoke-TelemetryWorkflow -Extra @{
                    AIModelDirectory = $models; AIConfigPath = $config; RetrainExportPath = $export; ConsumeRetrainQueue = $true
                }
            }
            finally {
                [Environment]::SetEnvironmentVariable('PYTHONUNBUFFERED', $savedUnbuffered, 'Process')
            }

            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 1
            $echo = $run.Result.RemediationTelemetryResponses[0]
            $orig = @($echo.orig_argv)
            $orig[1] | Should -BeExactly '-u'
            $orig[2] | Should -BeExactly $script:Echo
            $echo.argv0 | Should -BeExactly $script:Echo
            $payload = Get-EchoPayload -Run $run
            $want = @('--servername', 'PROBE-SRV', '--analysistype', 'Full', '--remediationoutcomejson', $payload,
                '--modeldir', $models, '--configpath', $config, '--exportretrainpath', $export, '--consumeexportqueue')
            Format-Argv $echo.argv | Should -BeExactly (Format-Argv $want)
            $fields = ConvertFrom-Json -InputObject $payload
            $fields.context.output | Should -BeExactly 'said "done" in C:\temp\'
            $fields.context.errors | Should -BeExactly "line one`r`nline two"
        }

        It 'passes a server name holding a quote as one argument' {
            $server = 'x" --modeldir "C:\evil'
            $run = Invoke-TelemetryWorkflow -Server $server
            $argv = @($run.Result.RemediationTelemetryResponses[0].argv)
            $argv[0] | Should -BeExactly '--servername'
            $argv[1] | Should -BeExactly $server
            $argv -ccontains '--modeldir' | Should -BeFalse
        }

        It 'passes a server name holding a raw CR LF as one argument' {
            $server = "SRV`r`nSECOND"
            $run = Invoke-TelemetryWorkflow -Server $server
            $argv = @($run.Result.RemediationTelemetryResponses[0].argv)
            $argv[1] | Should -BeExactly $server
            $argv[2] | Should -BeExactly '--analysistype'
        }
    }

    Context 'payload' {
        It 'sends success <WantSuccess> from the pattern path when the Status is <RowLabel>' -ForEach @(
            @{ RowLabel = 'Success'; StatusValue = 'Success'; WantSuccess = $true }
            @{ RowLabel = 'success in lower case'; StatusValue = 'success'; WantSuccess = $true }
            @{ RowLabel = 'Failed'; StatusValue = 'Failed'; WantSuccess = $false }
            @{ RowLabel = 'ManualActionRequired'; StatusValue = 'ManualActionRequired'; WantSuccess = $false }
            @{ RowLabel = 'SkippedWhatIf'; StatusValue = 'SkippedWhatIf'; WantSuccess = $false }
            @{ RowLabel = 'FailedInvalidInput'; StatusValue = 'FailedInvalidInput'; WantSuccess = $false }
            @{ RowLabel = 'Pending'; StatusValue = 'Pending'; WantSuccess = $false }
            @{ RowLabel = 'Succeeded'; StatusValue = 'Succeeded'; WantSuccess = $false }
            @{ RowLabel = 'null'; StatusValue = $null; WantSuccess = $false }
            @{ RowLabel = 'a two-element array'; StatusValue = @('Success', 'Success'); WantSuccess = $false }
            @{ RowLabel = 'Success with a zero-width space'; StatusValue = ('Success' + [char]0x200B); WantSuccess = $false }
            @{ RowLabel = 'SuccessWithErrors'; StatusValue = 'SuccessWithErrors'; WantSuccess = $false }
        ) {
            $pr52Status = $StatusValue
            $run = Invoke-TelemetryWorkflow
            # Premise: the action result carries the row's value unchanged.
            $sent = $run.Result.RemediationResults[0].Status
            if ($null -eq $StatusValue) { $sent | Should -BeNullOrEmpty }
            elseif ($StatusValue -is [array]) { @($sent).Count | Should -Be 2 }
            else {
                ([string]$sent).Length | Should -Be $StatusValue.Length
                [string]::Equals([string]$sent, $StatusValue, [System.StringComparison]::Ordinal) | Should -BeTrue
            }
            $fields = ConvertFrom-Json -InputObject (Get-EchoPayload -Run $run)
            $fields.success -is [bool] | Should -BeTrue
            $fields.success | Should -Be $WantSuccess
        }

        It 'keeps outcome as the Status text on the pattern path' {
            $pr52Status = 'Failed'
            $run = Invoke-TelemetryWorkflow
            $fields = ConvertFrom-Json -InputObject (Get-EchoPayload -Run $run)
            $fields.outcome | Should -BeExactly 'Failed'
        }

        It 'sends success true and outcome Success from the recommendation path' {
            $run = Invoke-TelemetryWorkflow -Site recommendation
            $fields = ConvertFrom-Json -InputObject (Get-EchoPayload -Run $run)
            $fields.error_type | Should -BeExactly 'REC_SVC003'
            $fields.success -is [bool] | Should -BeTrue
            $fields.success | Should -BeTrue
            $fields.outcome | Should -BeExactly 'Success'
        }

        It 'sends success false and outcome Failed from the recommendation path' {
            $pr52Status = 'Failed'
            $run = Invoke-TelemetryWorkflow -Site recommendation
            $fields = ConvertFrom-Json -InputObject (Get-EchoPayload -Run $run)
            $fields.success -is [bool] | Should -BeTrue
            $fields.success | Should -BeFalse
            $fields.outcome | Should -BeExactly 'Failed'
        }

        It 'carries the fields remediationOutcomeInput requires' {
            $run = Invoke-TelemetryWorkflow
            $payload = Get-EchoPayload -Run $run
            $fields = ConvertFrom-Json -InputObject $payload
            $fields.error_type | Should -BeExactly 'ServiceRestartLoop'
            $fields.action | Should -BeExactly 'REM_RestartService_Generic'
            $fields.success -is [bool] | Should -BeTrue
            # The raw text: pwsh 7 ConvertFrom-Json turns an ISO-8601 string into a DateTime.
            $payload | Should -Match '"timestamp":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}(Z|[+-]\d{2}:\d{2})"'
        }
    }

    Context 'argument helper' {
        It 'fails the workflow before any action runs when the argument helper file is missing' {
            Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
            Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
            $run = Invoke-TelemetryWorkflow
            $run.Result.OverallStatus | Should -BeExactly 'FailedWithError'
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry needs ' | Should -Be 1
            Test-Path -LiteralPath $script:ActionRan | Should -BeFalse
            Test-Path -LiteralPath $script:EchoRan | Should -BeFalse
            Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
        }

        It 'fails the workflow before any action runs when the helper file is missing, under -ErrorAction SilentlyContinue' {
            Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
            Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
            $run = Invoke-TelemetryWorkflow -Extra @{ ErrorAction = 'SilentlyContinue' }
            $run.Result.OverallStatus | Should -BeExactly 'FailedWithError'
            Test-Path -LiteralPath $script:ActionRan | Should -BeFalse
            Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
        }

        It 'runs without the argument helper when telemetry is off' {
            Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
            Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
            $run = Invoke-TelemetryWorkflow -NoTelemetry
            $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
            $run.Result.ActionsExecutedCount | Should -Be 1
            Should -Invoke Test-Path -Times 0 -Exactly -ParameterFilter { $LiteralPath -like '*ConvertTo-NativeArgumentString.ps1' }
        }

        It 'logs a warning and returns the workflow result when an argument holds a NUL' {
            $run = Invoke-TelemetryWorkflow -Server "SRV$([char]0)X"
            $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
            $run.Result.ActionsExecutedCount | Should -Be 1
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped; its arguments could not be quoted' | Should -Be 1
            Test-Path -LiteralPath $script:EchoRan | Should -BeFalse
        }
    }

    Context 'engine failure' {
        It 'logs the exit code and stderr and returns no response when the engine exits 2' {
            $run = Invoke-TelemetryWorkflow -Engine $script:Exit2
            $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'AI engine returned non-zero exit while recording remediation outcome. ExitCode: 2.' | Should -Be 1
            Get-LogMatchCount -Run $run -Text 'pr52 envelope on stderr' | Should -Be 1
        }

        It 'logs empty output and returns no response when the engine prints nothing' {
            $run = Invoke-TelemetryWorkflow -Engine $script:Empty
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'AI engine returned empty output while recording remediation outcome.' | Should -Be 1
            Get-LogMatchCount -Run $run -Text 'Failed to parse AI engine response' | Should -Be 0
        }

        It 'logs an unparseable response and returns no response' {
            $run = Invoke-TelemetryWorkflow -Engine $script:NotJson
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'Failed to parse AI engine response for remediation telemetry.' | Should -Be 1
        }

        It 'logs a dispatch failure when Python cannot start' {
            $run = Invoke-TelemetryWorkflow -PythonExe (Join-Path $TestDrive 'no-such-python.exe')
            $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
            $run.Result.ActionsExecutedCount | Should -Be 1
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry dispatch failed' | Should -Be 1
        }

        It 'logs a dispatch failure when the payload exceeds the command-line limit' {
            $pr52Output = 'x' * 40000
            $run = Invoke-TelemetryWorkflow
            $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
            $run.Result.ActionsExecutedCount | Should -Be 1
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry dispatch failed' | Should -Be 1
        }
    }

    Context 'the real engine' -Tag 'PythonEngine' {
        # Needs the packages in requirements.txt (CI's Pester job installs them). The record and
        # proof workflows install none, so they exclude this tag.
        BeforeAll {
            # The model directory sits in a folder only the current user, SYSTEM and Administrators can write,
            # so that it passes the PR-66 check on hosts whose TEMP grants Users write access (CI's sandbox).
            . (Join-Path $script:RepoRoot 'tests\Powershell\_support\New-TrustedModelDirectory.ps1')
            $script:Models = New-TrustedModelDirectory -Container (Join-Path $TestDrive 'trusted') -Leaf 'real models'
            $script:AIConfig = Join-Path $script:RepoRoot 'src\config\ai_config.json'
            $setup = Join-Path $script:RepoRoot 'tests\Python\helpers\setup_dummy_models_for_ps_integration.py'
            $setupLog = Join-Path $TestDrive 'setup-models.log'
            & $script:Python $setup $script:Models $script:AIConfig *> $setupLog
            if ($LASTEXITCODE -ne 0) { throw "Building the dummy models failed with exit code $LASTEXITCODE; see $setupLog." }
            # Premise (PR-66): the model directory under TestDrive passes the ACL check on this host. The
            # reason names the path and the principal when it does not. Dot-sourced here only, in this
            # Context's scope; the argv rows check that the workflow loads the helper itself.
            . (Join-Path $script:RepoRoot 'src\Powershell\utils\Test-ModelDirectoryTrust.ps1')
            $trust = Test-ModelDirectoryTrust -Path $script:Models
            if ($trust.Status -cne 'Trusted') { throw "PR-66 premise: the TestDrive model directory is $($trust.Status): $($trust.Reason)" }
        }

        It 'records the outcome through invoke_ai_engine.py' {
            $run = Invoke-TelemetryWorkflow -Engine (Join-Path $script:RepoRoot 'src\Python\invoke_ai_engine.py') -Extra @{
                AIModelDirectory = $script:Models; AIConfigPath = $script:AIConfig
            }
            @($run.Result.RemediationTelemetryResponses).Count | Should -Be 1
            $run.Result.RemediationTelemetryResponses[0].remediation_outcome.status | Should -BeExactly 'processed'
            Get-LogMatchCount -Run $run -Text 'recording remediation outcome' | Should -Be 0
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry' | Should -Be 0
        }
    }
}

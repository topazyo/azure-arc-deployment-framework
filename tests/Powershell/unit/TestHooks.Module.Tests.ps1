# AR-67 (PR-45): production functions used to read ARC_* environment variables as test hooks
# (canned data, a skipped version probe, stubbed process results). The hooks are removed. Each
# row below sets one of them and shows that Get-PredictiveInsights takes its real path anyway;
# the last Describe turns the card's `git grep` into a row. The Test-ArcPrerequisites rows are
# in Prerequisites.Module.Tests.ps1, the Start-ArcDiagnostics row in Test-Diagnostics.Tests.ps1.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src'))
    Import-Module (Join-Path $script:SrcRoot 'Powershell\AzureArcFramework.psd1') -Force

    $script:HookNames = 'ARC_AI_FORCE_MOCKS', 'ARC_AI_FORCE_PYTHON_FAIL'
    $script:SavedEnv = @{}
    foreach ($envName in $script:HookNames) {
        $script:SavedEnv[$envName] = [Environment]::GetEnvironmentVariable($envName, 'Process')
    }

    # Stands in for invoke_ai_engine.py; Start-PredictiveInsightsProcess is mocked, so it never runs.
    $script:Engine = Join-Path $TestDrive 'invoke_ai_engine.py'
    Set-Content -LiteralPath $script:Engine -Value '# not run'
}

AfterAll {
    foreach ($envName in $script:SavedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($envName, $script:SavedEnv[$envName], 'Process')
    }
}

Describe 'Get-PredictiveInsights ignores the removed ARC_AI_* test hooks (AR-67)' {
    BeforeEach {
        foreach ($envName in $script:HookNames) {
            [Environment]::SetEnvironmentVariable($envName, $null, 'Process')
        }
        # The engine 'runs' as a fake process that exits with $script:EngineExit and writes a sentinel.
        $script:EngineExit = 0
        Mock python -ModuleName $script:ModuleName { }
        Mock python3 -ModuleName $script:ModuleName { }
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"engine-ran"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            $process = [pscustomobject]@{ ExitCode = $script:EngineExit }
            $process | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) $true }
            $process | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            $process
        }
        $script:Call = @{
            ServerName       = 'SRV-HOOK'
            ScriptPath       = $script:Engine
            PythonExecutable = 'python'
            CorrelationId    = 'cid-hook'
            MaxRetries       = 0
        }
    }

    AfterEach {
        foreach ($envName in $script:HookNames) {
            [Environment]::SetEnvironmentVariable($envName, $null, 'Process')
        }
    }

    It 'returns the engine output when no hook is set' {
        $result = Get-PredictiveInsights @script:Call

        $result.sentinel | Should -BeExactly 'engine-ran'
        $result.PSServerName | Should -BeExactly 'SRV-HOOK'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'still probes for Python with ARC_AI_FORCE_MOCKS=1 set' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        Mock python -ModuleName $script:ModuleName { throw 'python not found' }
        Mock python3 -ModuleName $script:ModuleName { throw 'python3 not found' }

        { Get-PredictiveInsights @script:Call } | Should -Throw -ExpectedMessage 'Python executable not found.'

        Should -Invoke python -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke python3 -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'runs the engine with ARC_AI_FORCE_MOCKS=1 and ARC_AI_FORCE_PYTHON_FAIL=1 set' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        $env:ARC_AI_FORCE_PYTHON_FAIL = '1'

        $result = Get-PredictiveInsights @script:Call

        $result.sentinel | Should -BeExactly 'engine-ran'
        Should -Invoke python -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'reports a failed launch with ARC_AI_FORCE_MOCKS=1 set' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName { throw 'sentinel launch failure' }

        { Get-PredictiveInsights @script:Call } | Should -Throw -ExpectedMessage 'sentinel launch failure'

        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'reports a launch that returns no process with ARC_AI_FORCE_MOCKS=1 set' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName { }

        { Get-PredictiveInsights @script:Call } | Should -Throw -ExpectedMessage '*null-valued expression*'

        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'falls back to python3 when the python probe fails' {
        Mock python -ModuleName $script:ModuleName { throw 'python not found' }

        $result = Get-PredictiveInsights @script:Call

        $result.sentinel | Should -BeExactly 'engine-ran'
        Should -Invoke python3 -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            (Split-Path -Leaf $FilePath) -like 'python3*'
        }
    }

    It 'reports a non-zero engine exit with ARC_AI_FORCE_MOCKS=1 set' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        $script:EngineExit = 3

        $err = { Get-PredictiveInsights @script:Call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 3 (CorrelationId: cid-hook).'

        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

Describe 'Production code names no ARC_* test hook (AR-67)' {
    It 'has no ARC_PREREQ_, ARC_DIAG_ or ARC_AI_ name in any file under src' {
        # The text files under src, as the card's `git grep ... -- src` sees them; build output such
        # as __pycache__ is left out.
        $textTypes = '.ps1', '.psm1', '.psd1', '.py', '.json', '.md', '.yml', '.yaml', '.txt', '.ini', '.cfg'
        $files = @(Get-ChildItem -LiteralPath $script:SrcRoot -Recurse -File |
                Where-Object { $_.Extension -in $textTypes -and $_.FullName -notmatch '[\\/]__pycache__[\\/]' })
        # Premise: the scan reads the four files the hooks were removed from.
        $names = @($files | ForEach-Object { $_.Name })
        foreach ($expected in 'Test-ArcPrerequisites.ps1', 'Start-ArcDiagnostics.ps1', 'Get-PredictiveInsights.ps1', 'Start-AIRemediationWorkflow.ps1') {
            $names | Should -Contain $expected
        }

        # The hook names as written, in any file; and in PowerShell files any $env: read of one
        # in any case, because Windows environment-variable names ignore case.
        $named = @($files | Select-String -Pattern 'ARC_(PREREQ|DIAG|AI)_' -CaseSensitive)
        $psFiles = @($files | Where-Object { $_.Extension -in '.ps1', '.psm1', '.psd1' })
        $envReads = @($psFiles | Select-String -Pattern '\$env:ARC_(PREREQ|DIAG|AI)_')
        $hits = @($named + $envReads | ForEach-Object { "$($_.Filename):$($_.LineNumber)" } | Sort-Object -Unique)
        ($hits -join ', ') | Should -BeExactly ''
    }
}

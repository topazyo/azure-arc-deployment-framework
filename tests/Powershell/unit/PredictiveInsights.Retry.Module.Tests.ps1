# AR-89 (PR-56): no exit call or emit_error in src/Python passes 4 or 5, so Get-PredictiveInsights no longer
# runs the engine again after it exits 5. A run that finishes is not run again, whatever its exit
# code; only a timed-out run is retried, up to -MaxRetries times. Start-PredictiveInsightsProcess and Start-Sleep are
# mocked in the module, so no engine runs and no retry delay is spent.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src'))
    Import-Module (Join-Path $script:SrcRoot 'Powershell\AzureArcFramework.psd1') -Force

    # Stands in for invoke_ai_engine.py; Start-PredictiveInsightsProcess is mocked, so it never runs.
    $script:Engine = Join-Path $TestDrive 'invoke_ai_engine.py'
    Set-Content -LiteralPath $script:Engine -Value '# not run'
}

Describe 'Get-PredictiveInsights retries only a timed-out engine (AR-89)' {
    BeforeEach {
        # $script:Plan holds one step per launch: Finishes ($false = still running at the timeout)
        # and Exit. A launch past the end of the plan repeats its last step. Each fake process
        # carries its own step as note properties, so WaitForExit reads $this, not script state.
        $script:Plan = @(@{ Finishes = $true; Exit = 0 })
        $script:Launch = 0
        $script:OutputPaths = @()
        Mock python -ModuleName $script:ModuleName { }
        Mock python3 -ModuleName $script:ModuleName { }
        Mock Start-Sleep -ModuleName $script:ModuleName { }
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName {
            $script:Launch++
            $script:OutputPaths += $RedirectStandardOutput, $RedirectStandardError
            $step = $script:Plan[[Math]::Min($script:Launch, $script:Plan.Count) - 1]
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"engine-ran"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            $process = [pscustomobject]@{ ExitCode = $step.Exit; Finishes = $step.Finishes }
            $process | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) $this.Finishes }
            $process | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            $process
        }
        $script:Call = @{
            ServerName       = 'SRV-RETRY'
            ScriptPath       = $script:Engine
            PythonExecutable = 'python'
            CorrelationId    = 'cid-retry'
            MaxRetries       = 2
            TimeoutSeconds   = 10
        }
    }

    It 'runs an engine that exits <ExitValue> once and throws its exit code' -ForEach @(
        @{ ExitValue = 1 }
        @{ ExitValue = 2 }
        @{ ExitValue = 5 }
    ) {
        $script:Plan = @(@{ Finishes = $true; Exit = $ExitValue })

        $err = { Get-PredictiveInsights @script:Call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly "AI Engine script failed with exit code $ExitValue (CorrelationId: cid-retry)."

        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-Sleep -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'runs an engine that exits 0 once and returns its output' {
        $result = Get-PredictiveInsights @script:Call

        $result.sentinel | Should -BeExactly 'engine-ran'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-Sleep -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'runs a timed-out engine again MaxRetries times, then throws the timeout' {
        $script:Plan = @(@{ Finishes = $false; Exit = 0 })

        $err = { Get-PredictiveInsights @script:Call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine timed out after 10 seconds (CorrelationId: cid-retry).'

        # Two sleeps also show that the module-scoped Start-Sleep mock applies.
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 3 -Exactly
        Should -Invoke Start-Sleep -ModuleName $script:ModuleName -Times 2 -Exactly
        # Each run has its own two output files, and they are removed.
        @($script:OutputPaths | Sort-Object -Unique).Count | Should -Be 6
        @($script:OutputPaths | Where-Object { Test-Path -LiteralPath $_ }).Count | Should -Be 0
    }

    It 'stops after a retried timeout once the next run finishes with exit 0' {
        $script:Plan = @(@{ Finishes = $false; Exit = 0 }, @{ Finishes = $true; Exit = 0 })

        $result = Get-PredictiveInsights @script:Call

        $result.sentinel | Should -BeExactly 'engine-ran'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Start-Sleep -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'stops after a retried timeout once the next run exits 5, and throws exit code 5' {
        $script:Plan = @(@{ Finishes = $false; Exit = 0 }, @{ Finishes = $true; Exit = 5 })

        $err = { Get-PredictiveInsights @script:Call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 5 (CorrelationId: cid-retry).'

        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 2 -Exactly
        Should -Invoke Start-Sleep -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

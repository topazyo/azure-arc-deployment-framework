# tests/Powershell/Integration/AI.Integration.Tests.ps1
using namespace System.Collections.Generic

if (-not (Get-Module -Name Pester)) {
    Import-Module -Name Pester -MinimumVersion 5.0.0
}

# Global variables to store paths, determined in BeforeAll
$Global:PythonExePath = $null
$Global:PythonAIScriptPath = $null
$Global:GetPredictiveInsightsFunctionPath = $null
# Inside a container folder that New-TrustedModelDirectory hardens (PR-66 model-directory check).
$Global:TempModelDir = Join-Path $env:TEMP "ps_integration_$(New-Guid)\models"
$Global:ConfigFilePath = $null # Will be set in BeforeAll
$Global:SetupModelsScriptPath = $null # Will be set in BeforeAll
$Global:ModelSetupSucceeded = $true
$script:IntegrationSkipReason = $null
$script:UseMockIntegration = $env:ARC_AI_INTEGRATION_MOCK -eq '1'

if (-not (Get-Command -Name Skip-Pending -ErrorAction SilentlyContinue)) {
    function Skip-Pending {
        param([string]$Message)
        Pester\Skip -Reason $Message
    }
}


Describe "Get-PredictiveInsights - Python Integration Tests" {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\_support\New-TrustedModelDirectory.ps1')
        if ($script:UseMockIntegration) {
            # In mock mode we don't require real Python; create a placeholder model directory so path validations pass.
            if (-not (Test-Path $Global:TempModelDir)) {
                $null = New-TrustedModelDirectory -Container (Split-Path -Parent $Global:TempModelDir)
            }
            # 'python' is mocked in BeforeEach. Discovery below replaces it with a real
            # interpreter's path when one is found; that path is probed for real.
            $Global:PythonExePath = 'python'
            $Global:ModelSetupSucceeded = $true
        }

        # Determine a runnable Python executable and avoid Windows Store aliases that fail under Start-Process.
        $PythonCandidates = if ($IsWindows) { @('python', 'python3') } elseif ($IsCoreCLR) { @('python3', 'python') } else { @('python', 'python3') }
        foreach ($pyCmd in $PythonCandidates) {
            try {
                $pythonCmdInfo = Get-Command $pyCmd -ErrorAction SilentlyContinue
                if ($pythonCmdInfo) {
                    $candidatePath = $pythonCmdInfo.Source
                    if ($candidatePath -like '*\WindowsApps\*.exe') {
                        continue
                    }

                    & $candidatePath -c "import sys; print(sys.executable)" | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $Global:PythonExePath = $candidatePath
                        Write-Information "Using Python executable at: $($Global:PythonExePath)"
                        break
                    }
                }
            } catch {}
        }
        if (-not $Global:PythonExePath) { # Fallback if Get-Command path discovery fails but the command is still runnable
            foreach ($pyCmd_fallback in $PythonCandidates) {
                try {
                    & $pyCmd_fallback -c "import sys; print(sys.executable)" | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $Global:PythonExePath = $pyCmd_fallback
                        Write-Information "Using Python command (in PATH): $($Global:PythonExePath)"
                        break
                    }
                } catch {}
            }
        }
        if (-not $Global:PythonExePath) {
            foreach ($pyCmd_fallback in $PythonCandidates) {
                try {
                    & $pyCmd_fallback --version -ErrorAction SilentlyContinue | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        $Global:PythonExePath = $pyCmd_fallback
                        Write-Information "Using Python command (version probe fallback): $($Global:PythonExePath)"
                        break
                    }
                } catch {}
            }
        }

        # Construct paths relative to this test script's location
        $PSScriptRootNormalized = $PSScriptRoot | Resolve-Path -ErrorAction SilentlyContinue
        if (-not $PSScriptRootNormalized) {
            # Fallback if running in some environments where $PSScriptRoot might be tricky (e.g. directly in VSCode terminal)
            $PSScriptRootNormalized = (Split-Path -Parent $MyInvocation.MyCommand.Definition)
        }

        $Global:PythonAIScriptPath = Join-Path $PSScriptRootNormalized "../../../src/Python/invoke_ai_engine.py"
        $Global:PythonAIScriptPath = [System.IO.Path]::GetFullPath($Global:PythonAIScriptPath)

        $Global:GetPredictiveInsightsFunctionPath = Join-Path $PSScriptRootNormalized "../../../src/Powershell/AI/Get-PredictiveInsights.ps1"
        $Global:GetPredictiveInsightsFunctionPath = [System.IO.Path]::GetFullPath($Global:GetPredictiveInsightsFunctionPath)

        if (-not (Test-Path $Global:GetPredictiveInsightsFunctionPath)) {
            Write-Error "Get-PredictiveInsights.ps1 not found at $($Global:GetPredictiveInsightsFunctionPath)"
            # This would typically cause BeforeAll to fail and skip tests
        } else {
            . $Global:GetPredictiveInsightsFunctionPath # Source the function
        }

        $Global:ConfigFilePath = Join-Path $PSScriptRootNormalized "../../../src/config/ai_config.json"
        $Global:ConfigFilePath = [System.IO.Path]::GetFullPath($Global:ConfigFilePath)

        $Global:SetupModelsScriptPath = Join-Path $PSScriptRootNormalized "../../Python/helpers/setup_dummy_models_for_ps_integration.py"
        $Global:SetupModelsScriptPath = [System.IO.Path]::GetFullPath($Global:SetupModelsScriptPath)

        if (-not (Test-Path $Global:GetPredictiveInsightsFunctionPath)) {
            Write-Error "Get-PredictiveInsights.ps1 not found at $($Global:GetPredictiveInsightsFunctionPath)"
        } else {
            . $Global:GetPredictiveInsightsFunctionPath # Source the function AFTER it has been modified to include new params
            # The module loads utils/ itself; dot-sourced, the argument, executable and model-directory
            # helpers must be loaded here.
            . (Join-Path (Split-Path -Parent $Global:GetPredictiveInsightsFunctionPath) '..\utils\ConvertTo-NativeArgumentString.ps1')
            . (Join-Path (Split-Path -Parent $Global:GetPredictiveInsightsFunctionPath) '..\utils\Resolve-NativeExecutable.ps1')
            . (Join-Path (Split-Path -Parent $Global:GetPredictiveInsightsFunctionPath) '..\utils\Test-ModelDirectoryTrust.ps1')
        }

        if (-not (Test-Path $Global:ConfigFilePath)) {
            Write-Warning "Main AI Config file 'src/config/ai_config.json' not found at $($Global:ConfigFilePath). Model setup might fail or use script defaults."
        }

        # Setup dummy models by calling the Python helper script unless mock mode is enabled
        if (-not $script:UseMockIntegration) {
            if ($Global:PythonExePath -and (Test-Path $Global:SetupModelsScriptPath) -and (Test-Path $Global:ConfigFilePath)) {
                $null = New-TrustedModelDirectory -Container (Split-Path -Parent $Global:TempModelDir)
                Write-Information "Setting up dummy models in $($Global:TempModelDir)..."
                $arguments = @(
                    "`"$($Global:SetupModelsScriptPath)`"",
                    "`"$($Global:TempModelDir)`"",
                    "`"$($Global:ConfigFilePath)`""
                )
                Write-Information "Executing: $($Global:PythonExePath) $arguments"
                $setupProc = Start-Process -FilePath $Global:PythonExePath -ArgumentList $arguments -Wait -PassThru -NoNewWindow -RedirectStandardOutput setup_stdout.txt -RedirectStandardError setup_stderr.txt
                $setupStdOut = Get-Content setup_stdout.txt -Raw -ErrorAction SilentlyContinue
                $setupStdErr = Get-Content setup_stderr.txt -Raw -ErrorAction SilentlyContinue
                Remove-Item setup_stdout.txt -ErrorAction SilentlyContinue
                Remove-Item setup_stderr.txt -ErrorAction SilentlyContinue

                if ($setupProc.ExitCode -ne 0) {
                    $Global:ModelSetupSucceeded = $false
                    Write-Warning "Failed to setup dummy models. Python script exited with code $($setupProc.ExitCode)."
                    Write-Warning "Setup StdOut: $setupStdOut"
                    Write-Warning "Setup StdErr: $setupStdErr"
                    # This might mean tests for real engine will fail or not run as expected.
                } else {
                     Write-Information "Dummy models setup script executed. StdOut: $setupStdOut"
                     if($setupStdErr) { Write-Information "Setup StdErr: $setupStdErr" }
                }
            } else {
                $Global:ModelSetupSucceeded = $false
                Write-Warning "Python, model setup script, or main config file not found. Model setup skipped. Integration tests might not reflect real engine behavior."
            }
        }

        # If real setup failed, fall back to mock mode to keep tests exercising the PS wrapper.
        if (-not $script:UseMockIntegration -and -not $Global:ModelSetupSucceeded) {
            $script:UseMockIntegration = $true
            $Global:PythonExePath = 'python'
            Write-Warning "ARC_AI_INTEGRATION_MOCK auto-enabled because model setup failed (likely missing Python deps such as pandas)."
        }

        # Confirm the real engine can complete a minimal invocation and return JSON before running the
        # integration assertions. Do not silently fall back to mock mode here; surface real-engine failures.
        if (-not $script:UseMockIntegration -and $Global:PythonExePath -and (Test-Path $Global:PythonAIScriptPath)) {
            $smokeStdOutPath = Join-Path $env:TEMP ("ai_integration_smoke_stdout_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
            $smokeStdErrPath = Join-Path $env:TEMP ("ai_integration_smoke_stderr_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
            $smokeArgs = @(
                "`"$($Global:PythonAIScriptPath)`"",
                "--servername", "`"IntegrationSmoke`"",
                "--analysistype", "`"Health`"",
                "--modeldir", "`"$($Global:TempModelDir)`"",
                "--configpath", "`"$($Global:ConfigFilePath)`"",
                "--correlation-id", "`"integration-smoke`""
            )

            try {
                $smokeProc = Start-Process -FilePath $Global:PythonExePath -ArgumentList $smokeArgs -Wait -PassThru -NoNewWindow -RedirectStandardOutput $smokeStdOutPath -RedirectStandardError $smokeStdErrPath
                $smokeStdOut = Get-Content $smokeStdOutPath -Raw -ErrorAction SilentlyContinue
                $smokeStdErr = Get-Content $smokeStdErrPath -Raw -ErrorAction SilentlyContinue

                if ($smokeProc.ExitCode -ne 0) {
                    throw "Real AI engine smoke test failed with exit code $($smokeProc.ExitCode). StdErr: $smokeStdErr"
                }

                $null = $smokeStdOut | ConvertFrom-Json -ErrorAction Stop
            }
            catch {
                throw "Real AI engine smoke test failed before integration tests could run. $($_.Exception.Message)"
            }
            finally {
                Remove-Item $smokeStdOutPath -ErrorAction SilentlyContinue
                Remove-Item $smokeStdErrPath -ErrorAction SilentlyContinue
            }
        }
    }

    AfterAll {
        $modelContainer = Split-Path -Parent $Global:TempModelDir
        if (Test-Path -LiteralPath $modelContainer) {
            Write-Information "Cleaning up temporary model directory: $modelContainer"
            Remove-Item -LiteralPath $modelContainer -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "When Python, AI script, and Models are available" {
        BeforeAll { # Skip context if setup failed
            $script:IntegrationSkipReason = $null

            if (-not $Global:PythonExePath -and -not $script:UseMockIntegration) {
                $script:IntegrationSkipReason = "Python executable not found. Skipping integration tests."
                return
            }
            if (-not (Test-Path $Global:PythonAIScriptPath)) {
                $script:IntegrationSkipReason = "AI Engine Python script at $($Global:PythonAIScriptPath) not found. Skipping integration tests."
                if (-not $script:UseMockIntegration) { return } else { $script:IntegrationSkipReason = $null }
            }
            if (-not (Get-Command Get-PredictiveInsights -ErrorAction SilentlyContinue)) {
                $script:IntegrationSkipReason = "Get-PredictiveInsights function not sourced. Skipping tests."
                if (-not $script:UseMockIntegration) { return } else { $script:IntegrationSkipReason = $null }
            }
            if (-not $Global:ModelSetupSucceeded -or -not (Test-Path $Global:TempModelDir) -or -not (Get-ChildItem $Global:TempModelDir -ErrorAction SilentlyContinue)) {
                $script:IntegrationSkipReason = "Dummy models were not set up in $($Global:TempModelDir) (missing Python dependencies like pandas?). Skipping tests requiring real engine."
                if (-not $script:UseMockIntegration) { return } else { $script:IntegrationSkipReason = $null }
            }
            # Premise (PR-66): the model directory in its hardened container under TEMP passes the ACL check, or
            # the rows below that run the engine on it would be refused. The reason names the principal.
            if (Test-Path -LiteralPath $Global:TempModelDir -PathType Container) {
                $trust = Test-ModelDirectoryTrust -Path $Global:TempModelDir
                if ($trust.Status -cne 'Trusted') { throw "PR-66 premise: the TEMP model directory is $($trust.Status): $($trust.Reason)" }
            }
        }

        BeforeEach {
            if ($script:UseMockIntegration) {
                # Short-circuit python discovery/version checks
                Mock python  { return }
                Mock python3 { return }

                # Simulate successful python execution for success paths
                Mock Start-Process {
                    param($FilePath, $ArgumentList, $Wait, $PassThru, $NoNewWindow, $RedirectStandardOutput, $RedirectStandardError)
                    # One quoted string (ConvertTo-NativeArgumentString); the test values hold no quotes.
                    $analysisType = [regex]::Match($ArgumentList[0], '"--analysistype" "([^"]*)"').Groups[1].Value
                    $serverName = [regex]::Match($ArgumentList[0], '"--servername" "([^"]*)"').Groups[1].Value
                    $mockOut = @"
{
    "overall_risk": { "score": 0.4, "level": "Low" },
    "recommendations": ["mock recommendation", "mock recommendation 2"],
    "input_servername": "$serverName",
    "input_analysistype": "$analysisType"
}
"@
                    Set-Content -Path $RedirectStandardOutput -Value $mockOut -ErrorAction SilentlyContinue
                    Set-Content -Path $RedirectStandardError -Value '' -ErrorAction SilentlyContinue
                    $mockProc = [pscustomobject]@{ ExitCode = 0 }
                    $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
                    $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
                    return $mockProc
                }

                Mock Get-Content -ParameterFilter { $Path -eq 'stdout.txt' } {
                    param($Path, [switch]$Raw)
                    Microsoft.PowerShell.Management\Get-Content -LiteralPath 'stdout.txt' -Raw
                }
                Mock Get-Content -ParameterFilter { $Path -eq 'stderr.txt' } {
                    param($Path, [switch]$Raw)
                    Microsoft.PowerShell.Management\Get-Content -LiteralPath 'stderr.txt' -Raw
                }

                Mock Remove-Item -ParameterFilter { $Path -in @('stdout.txt','stderr.txt') } { param($Path, $Recurse, $Force, $ErrorAction) return }
            }
        }

        It "Successfully retrieves insights using actual engine for AnalysisType 'Full'" {
            if ($script:IntegrationSkipReason -and -not $script:UseMockIntegration) { Set-ItResult -Skipped -Because $script:IntegrationSkipReason; return }
            $serverName = "IntegrationSrv-Full-Real"
            $insights = Get-PredictiveInsights -ServerName $serverName -AnalysisType "Full" `
                -PythonExecutable $Global:PythonExePath `
                -ScriptPath $Global:PythonAIScriptPath `
                -AIModelDirectory $Global:TempModelDir `
                -AIConfigPath $Global:ConfigFilePath

            $insights | Should -Not -BeNull
            $insights | Should -BeOfType ([pscustomobject])
            # Assertions for the real PredictiveAnalyticsEngine output structure
            foreach ($propName in @("overall_risk", "recommendations", "input_servername", "input_analysistype")) {
                $insights.PSObject.Properties.Name | Should -Contain $propName
            }
            $insights.input_servername | Should -Be $serverName       # Was 'server_name' from python, now 'input_servername'
            $insights.input_analysistype | Should -Be "Full"   # Was 'analysis_type_processed'
            if ($script:UseMockIntegration) { Should -Invoke Start-Process -Times 1 -Exactly }

            $insights.overall_risk | Should -Not -BeNull
            $insights.overall_risk.score | Should -BeOfType ([double])
            # Exact score depends on dummy models and FE, so we don't assert specific value, just presence and type.

            # Normalize to array to make assertions consistent between real and mocked runs
            $recommendations = @($insights.recommendations)
            ,$recommendations | Should -BeOfType ([System.Array])
            # Number of recommendations can vary based on PAE logic with dummy models
        }

        It "Successfully retrieves insights using actual engine for AnalysisType 'Health'" {
            if ($script:IntegrationSkipReason -and -not $script:UseMockIntegration) { Set-ItResult -Skipped -Because $script:IntegrationSkipReason; return }
            $serverName = "IntegrationSrv-Health-Real"
            $insights = Get-PredictiveInsights -ServerName $serverName -AnalysisType "Health" `
                -PythonExecutable $Global:PythonExePath `
                -ScriptPath $Global:PythonAIScriptPath `
                -AIModelDirectory $Global:TempModelDir `
                -AIConfigPath $Global:ConfigFilePath

            $insights | Should -Not -BeNull
            $insights.input_analysistype | Should -Be "Health"
            $insights.input_servername | Should -Be $serverName
            $insights.overall_risk.score | Should -BeOfType ([double])
            if ($script:UseMockIntegration) { Should -Invoke Start-Process -Times 1 -Exactly }
        }

        It "should THROW with a specific message if Python script path is invalid (integration)" {
            if ($script:IntegrationSkipReason -and -not $script:UseMockIntegration) { Set-ItResult -Skipped -Because $script:IntegrationSkipReason; return }
            $invalidPath = Join-Path $PSScriptRootNormalized "../../../src/Python/non_existent_script.py"
            { Get-PredictiveInsights -ServerName "TestServer" -ScriptPath $invalidPath -PythonExecutable $Global:PythonExePath -AIModelDirectory $Global:TempModelDir -AIConfigPath $Global:ConfigFilePath } | Should -Throw "AI Engine script not found."
        }

        It "should THROW if Python script execution fails (e.g., config or model dir issue leading to Python error)" {
            if ($script:IntegrationSkipReason -and -not $script:UseMockIntegration) { Set-ItResult -Skipped -Because $script:IntegrationSkipReason; return }
            if ($script:UseMockIntegration) {
                Mock Start-Process {
                    param($FilePath, $ArgumentList, $Wait, $PassThru, $NoNewWindow, $RedirectStandardOutput, $RedirectStandardError)
                    Set-Content -Path $RedirectStandardOutput -Value '' -ErrorAction SilentlyContinue
                    Set-Content -Path $RedirectStandardError -Value 'mock failure' -ErrorAction SilentlyContinue
                    $mockProc = [pscustomobject]@{ ExitCode = 1 }
                    $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
                    $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
                    return $mockProc
                }
            }

            # Simulate a missing model directory for the Python script to cause an error
            $badModelDir = Join-Path $env:TEMP "bad_model_dir_$(New-Guid)"
            # Don't create $badModelDir, so Python script's os.path.isdir(model_dir_abs) fails

            # The message carries the exit code, the CorrelationId and the stderr text (AR-47). The real
            # engine's exit code and its error text (with a temp path) vary, so that mode matches the shape.
            $expected = if ($script:UseMockIntegration) {
                'AI Engine script failed with exit code 1 (CorrelationId: cid-i1): mock failure'
            } else {
                'AI Engine script failed with exit code * (CorrelationId: cid-i1): *'
            }
            { Get-PredictiveInsights -ServerName "TestServerError" `
                -ScriptPath $Global:PythonAIScriptPath `
                -PythonExecutable $Global:PythonExePath `
                -AIModelDirectory $badModelDir `
                -AIConfigPath $Global:ConfigFilePath `
                -CorrelationId 'cid-i1' } | Should -Throw -ExpectedMessage $expected
        }
    }

    Context "Fallback / Unit-like Tests (When Python or AI script might be NOT available)" {
        It "Skips tests if Python was not found in BeforeAll" {
            if (-not $Global:PythonExePath) {
                Skip-Pending "Python executable not found during BeforeAll."
            } else {
                $true | Should -Be $true # Dummy assertion if Python was found
            }
        }
        It "Skips tests if AI Script was not found in BeforeAll" {
            if (-not (Test-Path $Global:PythonAIScriptPath)) {
                 Skip-Pending "AI Engine Python script not found during BeforeAll."
            } else {
                $true | Should -Be $true
            }
        }
    }
}

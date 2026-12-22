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

# These tests run the real AI engine, which needs the packages in requirements.txt, so the Describe carries
# the PythonEngine tag. A missing interpreter or a failed model setup fails the Describe; it is not a skip,
# which would leave CI green.
Describe "Get-PredictiveInsights - Python Integration Tests" -Tag 'PythonEngine' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\_support\New-TrustedModelDirectory.ps1')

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

        if (-not $Global:PythonExePath) {
            throw 'No Python interpreter found on PATH. These tests run the real AI engine.'
        }

        # Setup dummy models by calling the Python helper script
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
            Write-Warning "Setup StdOut: $setupStdOut"
            Write-Warning "Setup StdErr: $setupStdErr"
            throw "The dummy-model setup script exited with code $($setupProc.ExitCode). Its output is in the warnings above."
        }
        Write-Information "Dummy models setup script executed. StdOut: $setupStdOut"
        if ($setupStdErr) { Write-Information "Setup StdErr: $setupStdErr" }

        # Confirm the real engine can complete a minimal invocation and return JSON before running the
        # integration assertions.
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

    AfterAll {
        $modelContainer = Split-Path -Parent $Global:TempModelDir
        if (Test-Path -LiteralPath $modelContainer) {
            Write-Information "Cleaning up temporary model directory: $modelContainer"
            Remove-Item -LiteralPath $modelContainer -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "When Python, AI script, and Models are available" {
        BeforeAll {
            # Premise (PR-66): the model directory in its hardened container under TEMP passes the ACL check, or
            # the rows below that run the engine on it would be refused. The reason names the principal.
            $trust = Test-ModelDirectoryTrust -Path $Global:TempModelDir
            if ($trust.Status -cne 'Trusted') { throw "PR-66 premise: the TEMP model directory is $($trust.Status): $($trust.Reason)" }
        }

        It "Successfully retrieves insights using actual engine for AnalysisType 'Full'" {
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

            $insights.overall_risk | Should -Not -BeNull
            $insights.overall_risk.score | Should -BeOfType ([double])
            # Exact score depends on dummy models and FE, so we don't assert specific value, just presence and type.

            # Normalize to array before the type check
            $recommendations = @($insights.recommendations)
            ,$recommendations | Should -BeOfType ([System.Array])
            # Number of recommendations can vary based on PAE logic with dummy models
        }

        It "Successfully retrieves insights using actual engine for AnalysisType 'Health'" {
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
        }

        It "should THROW with a specific message if Python script path is invalid (integration)" {
            $invalidPath = Join-Path $PSScriptRootNormalized "../../../src/Python/non_existent_script.py"
            { Get-PredictiveInsights -ServerName "TestServer" -ScriptPath $invalidPath -PythonExecutable $Global:PythonExePath -AIModelDirectory $Global:TempModelDir -AIConfigPath $Global:ConfigFilePath } | Should -Throw "AI Engine script not found."
        }

        It "should THROW if Python script execution fails (e.g., config or model dir issue leading to Python error)" {
            # Simulate a missing model directory for the Python script to cause an error
            $badModelDir = Join-Path $env:TEMP "bad_model_dir_$(New-Guid)"
            # Don't create $badModelDir, so Python script's os.path.isdir(model_dir_abs) fails

            # The message carries the exit code, the CorrelationId and the stderr text (AR-47). The engine's
            # exit code and its error text (with a temp path) vary, so this matches the shape.
            $expected = 'AI Engine script failed with exit code * (CorrelationId: cid-i1): *'
            { Get-PredictiveInsights -ServerName "TestServerError" `
                -ScriptPath $Global:PythonAIScriptPath `
                -PythonExecutable $Global:PythonExePath `
                -AIModelDirectory $badModelDir `
                -AIConfigPath $Global:ConfigFilePath `
                -CorrelationId 'cid-i1' } | Should -Throw -ExpectedMessage $expected
        }
    }
}

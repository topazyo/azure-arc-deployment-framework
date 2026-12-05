# tests/Powershell/unit/AI.Functions.Tests.ps1
using namespace System.Collections.Generic

if (-not (Get-Module -Name Pester)) {
    Import-Module -Name Pester -MinimumVersion 5.0.0
}

Describe "Get-PredictiveInsights AI Function" {
    # Helper script block for mocking python executable check
    $MockPythonCheck = {
        param($Command, $Arg)
        # Simulate python --version or python3 --version
        if (($Command -eq "python" -or $Command -eq "python3") -and $Arg -eq "--version") {
            # Write-Host "MockPythonCheck: Python version check for $Command"
            # To simulate python found, don't throw, $LASTEXITCODE will be 0 by default in Pester if no exception
            return # Empty return implies success for the version check
        }
        throw "MockPythonCheck: Unexpected command $Command $Arg"
    }

    # Store original Start-Process, Get-Content, Remove-Item if they exist, to restore them.
    # Pester typically handles this, but being explicit can help in complex scenarios.
    # For this example, we'll rely on Pester's scoping of Mocks.

    BeforeAll {
        # Source the function. Assumes test file is in tests/Powershell/unit/
        . "$PSScriptRoot/../../../src/Powershell/AI/Get-PredictiveInsights.ps1"
        # The module loads utils/ itself; dot-sourced, the argument helper must be loaded here.
        . "$PSScriptRoot/../../../src/Powershell/utils/ConvertTo-NativeArgumentString.ps1"
    }

    BeforeEach {
        $env:ARC_AI_FORCE_MOCKS = '1'
        Remove-Item Env:ARC_AI_FORCE_PYTHON_FAIL -ErrorAction SilentlyContinue
        # Default Mocks for successful path
        Mock Test-Path { param($Path) return $true } # Assume script path is valid by default
        # Mock the python version check to succeed by default
        Mock python { Invoke-Command -ScriptBlock $MockPythonCheck -ArgumentList "python", "--version" }
        Mock python3 { Invoke-Command -ScriptBlock $MockPythonCheck -ArgumentList "python3", "--version" }

        # Mock Start-Process to simulate successful Python script execution
        Mock Start-Process {
            param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value '{"overall_risk": {"score": 0.5, "level": "Medium"}, "recommendations": []}'
            Set-Content -Path $RedirectStandardError -Value ""
            $mockProc = [pscustomobject]@{ ExitCode = 0 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }

        Mock Remove-Item { } # Mock Remove-Item to do nothing for temp files
    }

    AfterEach {
        Remove-Item Env:ARC_AI_FORCE_MOCKS -ErrorAction SilentlyContinue
        Remove-Item Env:ARC_AI_FORCE_PYTHON_FAIL -ErrorAction SilentlyContinue
        # Clean up any temp files that might have been created if not mocked away by Remove-Item
        if (Test-Path "stdout.txt") { Remove-Item "stdout.txt" -Force }
        if (Test-Path "stderr.txt") { Remove-Item "stderr.txt" -Force }
    }

    It "should THROW if AI Engine script is not found" {
        Mock Test-Path { param($Path) return $false } # Override default to simulate not found
        { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "AI Engine script not found."
        Should -Invoke -CommandName Test-Path -Times 1 # Checks resolved path
    }

    It "should THROW if Python executable is not found" {
        $env:ARC_AI_FORCE_PYTHON_FAIL = '1'
        # Mock python and python3 to throw, simulating they are not found or not working
        Mock python   { throw "python not found" }
        Mock python3  { throw "python3 not found" }
        { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "Python executable not found."
        Should -Invoke -CommandName python -Times 1 # Tries 'python' first
        Should -Invoke -CommandName python3 -Times 1 # Then 'python3'
    }

    It "should successfully execute and parse valid JSON output from Python script" {
        $server = "TestServer001"
        $analysis = "Full"
        $expectedRiskLevel = "Medium" # Based on default mock Start-Process output

        $result = Get-PredictiveInsights -ServerName $server -AnalysisType $analysis

        $result | Should -Not -BeNull
        $result.overall_risk.level | Should -Be $expectedRiskLevel
        $result.PSServerName | Should -Be $server # Check added PS parameters
        $result.PSAnalysisType | Should -Be $analysis

        # Start-Process receives one string, every argument quoted (ConvertTo-NativeArgumentString).
        Should -Invoke -CommandName Start-Process -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "* `"--servername`" `"$server`" `"--analysistype`" `"$analysis`" *"
        }
        Should -Invoke -CommandName Remove-Item -Times 2 # For stdout and stderr temp files
    }

    It "should THROW if Python script returns non-zero exit code and provides stderr" {
        $errMsg = "Python script error"
        Mock Start-Process -MockWith {
            param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value ""
            Set-Content -Path $RedirectStandardError -Value $errMsg
            $mockProc = [pscustomobject]@{ ExitCode = 1 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "AI Engine script failed."
        # Warning/Error messages with $errMsg should be in the console output (Pester might capture this)
    }

    It "should return structured error if Python script returns non-zero exit code and stderr is JSON" {
        $errorJson = '{"error": "PythonDetailedError", "details": "Something specific failed"}'
        Mock Start-Process -MockWith {
            param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value ""
            Set-Content -Path $RedirectStandardError -Value $errorJson
            $mockProc = [pscustomobject]@{ ExitCode = 1 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        # The function currently throws a generic "AI Engine script failed."
        # To test returning the object, the function would need to change its throw behavior for JSON errors.
        # For now, we test the throw. If function is changed to `return $errorObject`, this test changes.
         { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "AI Engine script failed."
    }

    It "should THROW if Python script returns zero exit code but empty stdout" {
        Mock Start-Process -MockWith {
            param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value ""
            Set-Content -Path $RedirectStandardError -Value ""
            $mockProc = [pscustomobject]@{ ExitCode = 0 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "AI Engine returned empty output."
    }

    It "should THROW if Python script returns zero exit code but invalid JSON in stdout" {
        Mock Start-Process -MockWith {
            param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value "This is not JSON"
            Set-Content -Path $RedirectStandardError -Value ""
            $mockProc = [pscustomobject]@{ ExitCode = 0 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        { Get-PredictiveInsights -ServerName "server01" } | Should -Throw "JSON parsing failed."
    }

    It "should pass different AnalysisType parameters correctly to Python script" {
        $server = "TestServer002"
        $analysisTypesToTest = @("Health", "Failure", "Anomaly")

        foreach ($aType in $analysisTypesToTest) {
            # Reset Start-Process mock for verification if it's not in BeforeEach for parameter filter
            Mock Start-Process {
                param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError)
                Set-Content -Path $RedirectStandardOutput -Value ('{"overall_risk": {"score": 0.3, "level": "Low"}, "analysis_type_processed": "' + ([regex]::Match($ArgumentList[0], '"--analysistype" "([^"]*)"').Groups[1].Value) + '" }')
                Set-Content -Path $RedirectStandardError -Value ""
                $mockProc = [pscustomobject]@{ ExitCode = 0 }
                $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
                $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
                return $mockProc
            } -Verifiable

            $result = Get-PredictiveInsights -ServerName $server -AnalysisType $aType
            $result.analysis_type_processed | Should -Be $aType
            Should -Invoke -CommandName Start-Process -Times 1 -Exactly -ParameterFilter {
                $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "* `"--servername`" `"$server`" `"--analysistype`" `"$aType`" *"
            }
        }
    }

    It "should use specified PythonExecutable and ScriptPath if provided" {
        $customPython = "C:\custom\python.exe"
        $customScriptPath = "C:\custom\scripts\invoke_ai_engine.py"

        Mock Test-Path { param($Path) return $true } # Ensure Test-Path returns true for custom paths
           Mock Start-Process {
               param($FilePath, $ArgumentList, $Wait, $NoNewWindow, $PassThru, $RedirectStandardOutput, $RedirectStandardError, $ErrorAction)
             Set-Content -Path $RedirectStandardOutput -Value "{}"
             Set-Content -Path $RedirectStandardError -Value ""
             $mockProc = [pscustomobject]@{ ExitCode = 0 }
             $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
             $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
             return $mockProc
           } -Verifiable

        Get-PredictiveInsights -ServerName "serverX" -PythonExecutable $customPython -ScriptPath $customScriptPath | Should -Not -BeNull
        # Asserted here, not inside the mock: under ARC_AI_FORCE_MOCKS a failed Should in the
        # mock body is caught by Get-PredictiveInsights and replaced with a stubbed result.
        Should -Invoke -CommandName Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $customPython -and $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "`"$customScriptPath`" *"
        }
    }
}

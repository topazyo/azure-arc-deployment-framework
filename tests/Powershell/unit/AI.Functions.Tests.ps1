# tests/Powershell/unit/AI.Functions.Tests.ps1
using namespace System.Collections.Generic

if (-not (Get-Module -Name Pester)) {
    Import-Module -Name Pester -MinimumVersion 5.0.0
}

Describe "Get-PredictiveInsights AI Function" {
    # Store original Start-PredictiveInsightsProcess, Get-Content, Remove-Item if they exist, to restore them.
    # Pester typically handles this, but being explicit can help in complex scenarios.
    # For this example, we'll rely on Pester's scoping of Mocks.

    BeforeAll {
        # Source the function. Assumes test file is in tests/Powershell/unit/
        . "$PSScriptRoot/../../../src/Powershell/AI/Get-PredictiveInsights.ps1"
        # The module loads utils/ itself; dot-sourced, the argument, executable and model-directory
        # helpers must be loaded here.
        . "$PSScriptRoot/../../../src/Powershell/utils/ConvertTo-NativeArgumentString.ps1"
        . "$PSScriptRoot/../../../src/Powershell/utils/Resolve-NativeExecutable.ps1"
        . "$PSScriptRoot/../../../src/Powershell/utils/Test-ModelDirectoryTrust.ps1"
    }

    BeforeEach {
        # Default Mocks for successful path
        Mock Test-Path { param($Path) return $true } # Assume script path is valid by default
        # The version probe (`python --version`) succeeds by default: a mock that returns
        # nothing leaves $? true.
        Mock python { }
        Mock python3 { }

        # Mock Start-PredictiveInsightsProcess to simulate successful Python script execution
        Mock Start-PredictiveInsightsProcess {
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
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
        $expectedRiskLevel = "Medium" # Based on default mock Start-PredictiveInsightsProcess output

        $result = Get-PredictiveInsights -ServerName $server -AnalysisType $analysis

        $result | Should -Not -BeNull
        $result.overall_risk.level | Should -Be $expectedRiskLevel
        $result.PSServerName | Should -Be $server # Check added PS parameters
        $result.PSAnalysisType | Should -Be $analysis

        # Start-PredictiveInsightsProcess receives one string, every argument quoted (ConvertTo-NativeArgumentString).
        Should -Invoke -CommandName Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "* `"--servername`" `"$server`" `"--analysistype`" `"$analysis`" *"
        }
        Should -Invoke -CommandName Remove-Item -Times 2 # For stdout and stderr temp files
    }

    It "should THROW if Python script returns non-zero exit code and provides stderr" {
        $errMsg = "Python script error"
        Mock Start-PredictiveInsightsProcess -MockWith {
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value ""
            Set-Content -Path $RedirectStandardError -Value $errMsg
            $mockProc = [pscustomobject]@{ ExitCode = 1 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        # stderr is text: the message carries the exit code, the CorrelationId and the stderr lines (AR-47).
        $err = { Get-PredictiveInsights -ServerName "server01" -CorrelationId 'cid-u1' } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 1 (CorrelationId: cid-u1): Python script error'
    }

    It "should THROW with JSON stderr as unparsed text if Python script returns non-zero exit code" {
        $errorJson = '{"error": "PythonDetailedError", "details": "Something specific failed"}'
        Mock Start-PredictiveInsightsProcess -MockWith {
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
            Set-Content -Path $RedirectStandardOutput -Value ""
            Set-Content -Path $RedirectStandardError -Value $errorJson
            $mockProc = [pscustomobject]@{ ExitCode = 1 }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
            $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            return $mockProc
        }
        # stderr is never parsed as JSON (AGENTS section 8 S8.5, D-6): the JSON reaches the message as text.
        $err = { Get-PredictiveInsights -ServerName "server01" -CorrelationId 'cid-u2' } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-u2): ' + $errorJson)
    }

    It "should THROW if Python script returns zero exit code but empty stdout" {
        Mock Start-PredictiveInsightsProcess -MockWith {
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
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
        Mock Start-PredictiveInsightsProcess -MockWith {
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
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
            # Reset Start-PredictiveInsightsProcess mock for verification if it's not in BeforeEach for parameter filter
            Mock Start-PredictiveInsightsProcess {
                param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
                Set-Content -Path $RedirectStandardOutput -Value ('{"overall_risk": {"score": 0.3, "level": "Low"}, "analysis_type_processed": "' + ([regex]::Match($ArgumentList[0], '"--analysistype" "([^"]*)"').Groups[1].Value) + '" }')
                Set-Content -Path $RedirectStandardError -Value ""
                $mockProc = [pscustomobject]@{ ExitCode = 0 }
                $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
                $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
                return $mockProc
            } -Verifiable

            $result = Get-PredictiveInsights -ServerName $server -AnalysisType $aType
            $result.analysis_type_processed | Should -Be $aType
            Should -Invoke -CommandName Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
                $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "* `"--servername`" `"$server`" `"--analysistype`" `"$aType`" *"
            }
        }
    }

    It "should use specified PythonExecutable and ScriptPath if provided" {
        # The version probe runs the given path, so it must be a real interpreter: the first
        # python.exe on PATH outside WindowsApps, as NativeArgs.Module.Tests.ps1 picks it.
        $customPython = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
            Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
            Select-Object -First 1 -ExpandProperty Source
        $customPython | Should -Not -BeNullOrEmpty -Because 'this row needs python.exe on PATH'
        $customScriptPath = "C:\custom\scripts\invoke_ai_engine.py"

        Mock Test-Path { param($Path) return $true } # Ensure Test-Path returns true for custom paths
           Mock Start-PredictiveInsightsProcess {
               param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, $ErrorAction)
             Set-Content -Path $RedirectStandardOutput -Value "{}"
             Set-Content -Path $RedirectStandardError -Value ""
             $mockProc = [pscustomobject]@{ ExitCode = 0 }
             $mockProc | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) return $true }
             $mockProc | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
             return $mockProc
           } -Verifiable

        Get-PredictiveInsights -ServerName "serverX" -PythonExecutable $customPython -ScriptPath $customScriptPath | Should -Not -BeNull
        Should -Invoke -CommandName Start-PredictiveInsightsProcess -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $customPython -and $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike "`"$customScriptPath`" *"
        }
    }
}

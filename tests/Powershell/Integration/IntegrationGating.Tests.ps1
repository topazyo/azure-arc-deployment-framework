# tests/Powershell/Integration/IntegrationGating.Tests.ps1
#
# What AI.Integration.Tests.ps1 and EndToEnd.Tests.ps1 report when their prerequisites are missing (AR-132,
# AR-133). Each case runs one of those files with Pester in a child process, because the cases differ in
# environment variables and PATH. Windows only: it starts the shell this file runs in and uses .cmd files as a stand-in Python.
# The expected result lists pin the number of tests in each file: adding a test there means adding an entry here.

BeforeAll {
    # Run a suite in a child process. ARC_* and TEST_* variables are removed from the child, then -Environment
    # is applied. Returns the run's result, its failed-block messages, one record per
    # test and whether the framework module was loaded.
    function Invoke-SuiteInChild {
        param([string]$Suite, [hashtable]$Environment = @{}, [string]$FullName = '')

        $work = [System.IO.Path]::Combine($TestDrive, [guid]::NewGuid().ToString('N'))
        $null = [System.IO.Directory]::CreateDirectory($work)
        $childScript = [System.IO.Path]::Combine($work, 'child.ps1')
        $resultFile = [System.IO.Path]::Combine($work, 'result.json')
        [System.IO.File]::WriteAllText($childScript, @'
param([string]$Suite, [string]$ResultFile, [string]$PesterPath, [string]$FullName)
Import-Module $PesterPath
$configuration = New-PesterConfiguration
$configuration.Run.Path = $Suite
$configuration.Run.PassThru = $true
$configuration.Output.Verbosity = 'None'
if ($FullName) { $configuration.Filter.FullName = $FullName }
$run = & { Invoke-Pester -Configuration $configuration }
$report = [ordered]@{
    Result          = $run.Result
    BlockErrors     = @($run.FailedBlocks | ForEach-Object { $_.ErrorRecord[0].Exception.Message })
    Tests           = @($run.Tests | ForEach-Object {
            [ordered]@{ Name = $_.ExpandedName; Result = "$($_.Result)"; Message = "$($_.ErrorRecord | Select-Object -First 1)" }
        })
    FrameworkLoaded = [bool](Get-Module -Name AzureArcFramework)
}
[System.IO.File]::WriteAllText($ResultFile, (ConvertTo-Json -InputObject $report -Depth 4))
'@)

        # One quoted string: Windows PowerShell 5.1 (.NET Framework) has no ArgumentList. No value holds a quote or
        # ends in a backslash.
        $arguments = '-NoProfile -NonInteractive -File "{0}" -Suite "{1}" -ResultFile "{2}" -PesterPath "{3}"' -f $childScript,
            [System.IO.Path]::Combine($PSScriptRoot, $Suite), $resultFile, (Get-Module -Name Pester).Path
        if ($FullName) { $arguments += ' -FullName "{0}"' -f $FullName }
        $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($shell, $arguments)
        foreach ($name in @($startInfo.Environment.Keys)) {
            if ($name -like 'ARC_*' -or $name -like 'TEST_*') { $null = $startInfo.Environment.Remove($name) }
        }
        foreach ($name in $Environment.Keys) { $startInfo.Environment[$name] = $Environment[$name] }
        $startInfo.WorkingDirectory = $work
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        # The child's output is read and dropped: its warnings would read as this suite's.
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $null = $process.StandardOutput.ReadToEndAsync()
        $null = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(180000)) {
            # Kill($true) also ends the child's children; Windows PowerShell 5.1 has only Kill().
            try { $process.Kill($true) } catch { $process.Kill() }
            throw "The child run of $Suite did not finish in 180 seconds."
        }
        if (-not [System.IO.File]::Exists($resultFile)) {
            throw "The child run of $Suite wrote no result (exit code $($process.ExitCode))."
        }
        [System.IO.File]::ReadAllText($resultFile) | ConvertFrom-Json
    }

    $script:system32 = [System.Environment]::SystemDirectory
}

Describe 'AI.Integration.Tests.ps1 without a working Python setup' {
    It 'fails with the exit code when the model setup script fails' {
        # A stand-in interpreter that passes the discovery probe (-c) and then fails every script.
        $fakePython = [System.IO.Path]::Combine($TestDrive, 'fake-python')
        $null = [System.IO.Directory]::CreateDirectory($fakePython)
        foreach ($name in 'python.cmd', 'python3.cmd') {
            [System.IO.File]::WriteAllText([System.IO.Path]::Combine($fakePython, $name), "@if `"%~1`"==`"-c`" exit /b 0`r`n@exit /b 3`r`n")
        }

        $run = Invoke-SuiteInChild -Suite 'AI.Integration.Tests.ps1' -Environment @{ PATH = "$fakePython;$script:system32" }

        $run.BlockErrors | Should -BeExactly 'The dummy-model setup script exited with code 3. Its output is in the warnings above.'
        $run.Tests.Result | Should -BeExactly @('Failed', 'Failed', 'Failed', 'Failed')
    }

    It 'fails when no Python is on PATH' {
        $run = Invoke-SuiteInChild -Suite 'AI.Integration.Tests.ps1' -Environment @{ PATH = $script:system32 }

        $run.BlockErrors | Should -BeExactly 'No Python interpreter found on PATH. These tests run the real AI engine.'
        $run.Tests.Result | Should -BeExactly @('Failed', 'Failed', 'Failed', 'Failed')
    }
}

Describe 'EndToEnd.Tests.ps1 variable check' {
    BeforeAll {
        $script:setupTest = 'Should have required env vars for E2E'
    }

    It 'names the missing variables when ARC_E2E_FORCE_RUN is 1' {
        $run = Invoke-SuiteInChild -Suite 'EndToEnd.Tests.ps1' -Environment @{ ARC_E2E_FORCE_RUN = '1' }

        $setup = $run.Tests | Where-Object Name -CEQ $script:setupTest
        $setup.Result | Should -BeExactly 'Failed'
        $setup.Message | Should -BeLike "*'TEST_SERVER_NAME, TEST_WORKSPACE_ID, TEST_WORKSPACE_KEY'*"
        ($run.Tests | Where-Object Name -CNE $script:setupTest).Result | Should -BeExactly @('Skipped')
    }

    It 'names only the missing variables and not the value of the set one' {
        $value = [guid]::NewGuid().ToString('N')
        $run = Invoke-SuiteInChild -Suite 'EndToEnd.Tests.ps1' -Environment @{ ARC_E2E_FORCE_RUN = '1'; TEST_WORKSPACE_KEY = $value }

        $setup = $run.Tests | Where-Object Name -CEQ $script:setupTest
        $setup.Result | Should -BeExactly 'Failed'
        $setup.Message | Should -BeLike "*'TEST_SERVER_NAME, TEST_WORKSPACE_ID'*"
        $setup.Message | Should -Not -BeLike "*$value*"
    }

    It 'passes the variable check when all three variables are set' {
        # The filter selects the check alone: the other test would act on the named server.
        $run = Invoke-SuiteInChild -Suite 'EndToEnd.Tests.ps1' -FullName "*$script:setupTest" -Environment @{
            ARC_E2E_FORCE_RUN = '1'; TEST_SERVER_NAME = 'gating-server'; TEST_WORKSPACE_ID = 'gating-id'; TEST_WORKSPACE_KEY = 'gating-value'
        }

        ($run.Tests | Where-Object Name -CEQ $script:setupTest).Result | Should -BeExactly 'Passed'
        ($run.Tests | Where-Object Name -CNE $script:setupTest).Result | Should -BeExactly @('NotRun')
    }

    It 'skips with a reason when ARC_E2E_FORCE_RUN is not set' {
        $run = Invoke-SuiteInChild -Suite 'EndToEnd.Tests.ps1'

        $run.Tests.Result | Should -BeExactly @('Skipped', 'Skipped')
        ($run.Tests | Where-Object Name -CEQ $script:setupTest).Message | Should -BeLike '*E2E tests run only with ARC_E2E_FORCE_RUN=1*'
        $run.FrameworkLoaded | Should -BeFalse
    }
}

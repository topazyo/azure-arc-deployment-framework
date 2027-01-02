# tests/Powershell/unit/HostMutationGuard.Tests.ps1
#
# Tests for the Pester host sandbox (AR-72): tests/Powershell/_support/
# Enable-HostMutationGuard.ps1 and Assert-TestHostClean.ps1. Everything runs
# inside $TestDrive (throwaway git repositories, sandbox and watch roots), and the
# process TEMP/TMP that the guard changes are restored after each test. File
# writes use .NET APIs and module-qualified cmdlets, so global function stubs left
# by other test files cannot turn a write into a no-op.

BeforeAll {
    $script:SupportDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\_support'))
    $script:AssertScript = Join-Path $script:SupportDir 'Assert-TestHostClean.ps1'
    . (Join-Path $script:SupportDir 'Enable-HostMutationGuard.ps1')

    function script:New-TestRepo {
        param([string]$Name)
        $repo = Join-Path $TestDrive $Name
        [System.IO.Directory]::CreateDirectory($repo) | Out-Null
        git -C $repo init -q
        [System.IO.File]::WriteAllText((Join-Path $repo 'tracked.txt'), "original`n")
        [System.IO.File]::WriteAllText((Join-Path $repo '.gitignore'), "*.log`n")
        git -C $repo add tracked.txt .gitignore
        git -C $repo -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q -m init
        $repo
    }

    function script:Invoke-HostCheck {
        param([string]$Repo, [string]$Sandbox, [string[]]$Watch, [string[]]$Ignore = @(), [string[]]$Residual = @())
        $argList = @('-NoProfile', '-NonInteractive', '-File', $script:AssertScript,
            '-RepoRoot', $Repo, '-SandboxRoot', $Sandbox, '-WatchRoot') + $Watch
        if ($Ignore.Count) { $argList += @('-IgnoreUntracked') + $Ignore }
        if ($Residual.Count) { $argList += @('-ResidualRoot') + $Residual }
        # The .NET process class, not Get-Process: other test files define a
        # global Get-Process stub that shadows the cmdlet.
        $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $output = & $shell @argList 2>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}

Describe 'Enable-HostMutationGuard' {
    BeforeEach {
        $script:SavedTemp = $env:TEMP
        $script:SavedTmp = $env:TMP
        $script:SavedPyc = $env:PYTHONDONTWRITEBYTECODE
    }

    AfterEach {
        $env:TEMP = $script:SavedTemp
        $env:TMP = $script:SavedTmp
        $env:PYTHONDONTWRITEBYTECODE = $script:SavedPyc
    }

    It 'redirects TEMP and TMP into the sandbox and records the marker and checkout baseline' {
        $repo = New-TestRepo -Name 'guard-redirect'
        $sandbox = Join-Path $TestDrive 'sandbox-redirect'

        $state = Enable-HostMutationGuard -SandboxRoot $sandbox -RepoRoot $repo

        $expected = Join-Path $sandbox 'temp'
        $env:TEMP | Should -Be $state.SandboxTemp
        $env:TMP | Should -Be $state.SandboxTemp
        $state.SandboxTemp | Should -Be ([System.IO.Path]::GetFullPath($expected))
        [System.IO.Path]::GetTempPath().TrimEnd('\') | Should -Be $state.SandboxTemp
        $env:PYTHONDONTWRITEBYTECODE | Should -Be '1'
        [System.IO.File]::Exists((Join-Path $sandbox 'started-utc.txt')) | Should -BeTrue
        [System.IO.File]::Exists((Join-Path $sandbox 'checkout-baseline.txt')) | Should -BeTrue
    }

    It 'keeps the first start marker when called again' {
        $repo = New-TestRepo -Name 'guard-second'
        $sandbox = Join-Path $TestDrive 'sandbox-second'

        $first = Enable-HostMutationGuard -SandboxRoot $sandbox -RepoRoot $repo
        Start-Sleep -Milliseconds 50
        $second = Enable-HostMutationGuard -SandboxRoot $sandbox -RepoRoot $repo

        $second.StartedUtc | Should -Be $first.StartedUtc
    }
}

Describe 'Assert-TestHostClean.ps1' {
    BeforeEach {
        $script:SavedTemp = $env:TEMP
        $script:SavedTmp = $env:TMP
        $script:SavedPyc = $env:PYTHONDONTWRITEBYTECODE
        $script:Case = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $script:Repo = New-TestRepo -Name "repo-$script:Case"
        $script:Sandbox = Join-Path $TestDrive "sandbox-$script:Case"
        $script:Watch = Join-Path $TestDrive "watch-$script:Case"
        [System.IO.Directory]::CreateDirectory($script:Watch) | Out-Null
        $null = Enable-HostMutationGuard -SandboxRoot $script:Sandbox -RepoRoot $script:Repo
        # Writes below must be later than the marker's 2-second margin to count as
        # "during the run"; the margin itself is the reason for this pause.
        Start-Sleep -Seconds 3
    }

    AfterEach {
        $env:TEMP = $script:SavedTemp
        $env:TMP = $script:SavedTmp
        $env:PYTHONDONTWRITEBYTECODE = $script:SavedPyc
    }

    It 'passes when nothing changed' {
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'Host check passed'
    }

    It 'fails on a new untracked file in the checkout' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'new.txt'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape('Checkout changed by the test run: ?? new.txt'))
    }

    It 'fails on a modified tracked file' {
        [System.IO.File]::AppendAllText((Join-Path $script:Repo 'tracked.txt'), "changed`n")
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape('Checkout changed by the test run:  M tracked.txt'))
    }

    It 'fails on a new gitignored file in the checkout' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'run.log'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape('Checkout changed by the test run: !! run.log'))
    }

    It 'allows only the named result files' {
        [System.IO.File]::WriteAllText((Join-Path $script:Repo 'results.xml'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch -Ignore 'results.xml'
        $r.ExitCode | Should -Be 0
    }

    It 'fails on a file written under a watch root' {
        [System.IO.File]::WriteAllText((Join-Path $script:Watch 'leak.txt'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Written outside the sandbox: .*leak\.txt'
    }

    It 'fails on a copied file that keeps an old write time' {
        $path = Join-Path $script:Watch 'copied.txt'
        [System.IO.File]::WriteAllText($path, 'x')
        [System.IO.File]::SetLastWriteTimeUtc($path, [DateTime]::new(2000, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Written outside the sandbox: .*copied\.txt'
    }

    It 'reports but does not fail on a residual root inside a watch root' {
        $residual = Join-Path $script:Watch 'Logs'
        [System.IO.Directory]::CreateDirectory($residual) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $residual 'tool.log'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch -Residual $residual
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'residual: .*tool\.log'
    }

    It 'does not count files written inside the sandbox' {
        [System.IO.File]::WriteAllText((Join-Path ([System.IO.Path]::GetTempPath()) 'in-sandbox.txt'), 'x')
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Sandbox
        $r.ExitCode | Should -Be 0
    }

    It 'fails when the guard never ran' {
        [System.IO.File]::Delete((Join-Path $script:Sandbox 'started-utc.txt'))
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch $script:Watch
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'did not call Enable-HostMutationGuard'
    }

    It 'fails on a blank watch root' {
        $r = Invoke-HostCheck -Repo $script:Repo -Sandbox $script:Sandbox -Watch ' '
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Watch root is empty'
    }
}

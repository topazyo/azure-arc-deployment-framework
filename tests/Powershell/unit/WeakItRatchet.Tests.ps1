# Tests for tests/Powershell/_support/Test-WeakIt.ps1 (AR-81). Every case builds a
# small suite under TestDrive and runs the ratchet in a child process, so exit codes
# are the ones CI sees. The fixture Its live in here-strings and are never run.
# Cmdlets are module-qualified: an earlier file in the run (Validation.Tests.ps1)
# replaces New-Item, Add-Content, Test-Path and others with global functions.

BeforeAll {
    $script:RatchetScript = (Microsoft.PowerShell.Management\Resolve-Path (Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\_support\Test-WeakIt.ps1')).ProviderPath
    $script:HostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

    function Invoke-Ratchet {
        param([string]$Root, [switch]$Update)
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:RatchetScript,
            '-TestRoot', $Root, '-BaselinePath', (Microsoft.PowerShell.Management\Join-Path $Root 'baseline.json'))
        if ($Update) { $arguments += '-Update' }
        $output = & $script:HostExe @arguments 2>&1 | Microsoft.PowerShell.Utility\Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }

    function New-Suite {
        param([string]$Name, [hashtable]$Files)
        $root = Microsoft.PowerShell.Management\Join-Path $TestDrive $Name
        $null = Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $root -Force
        foreach ($entry in $Files.GetEnumerator()) {
            $path = Microsoft.PowerShell.Management\Join-Path $root $entry.Key
            $null = Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path (Microsoft.PowerShell.Management\Split-Path $path) -Force
            Microsoft.PowerShell.Management\Set-Content -LiteralPath $path -Value $entry.Value -Encoding UTF8
        }
        return $root
    }

    $script:BaseFile = @'
Describe 'Widget' {
    Context 'output' {
        It 'returns something' { Get-Widget | Should -Not -BeNullOrEmpty }
        It 'returns the id' { (Get-Widget).Id | Should -Be 7 }
    }
}
'@
}

Describe 'Test-WeakIt.ps1 ratchet' {
    It 'passes when the tree matches the baseline it generated' {
        $root = New-Suite 'match' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        (Invoke-Ratchet $root -Update).ExitCode | Should -Be 0
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'Weak-It ratchet: 1 weak It\(s\) \(0 with no assertion\) across 1 test file'
    }

    It 'fails on a new weak-only It and names it' {
        $root = New-Suite 'new-weak' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/B.Tests.ps1') -Encoding UTF8 -Value @'
Describe 'Gadget' { It 'does not throw' { { Get-Gadget } | Should -Not -Throw } }
'@
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'New weak It \(weak-only\): unit/B\.Tests\.ps1:1 :: Gadget > does not throw'
    }

    It 'fails on a new It with no assertion' {
        $root = New-Suite 'new-empty' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        Microsoft.PowerShell.Management\Add-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/A.Tests.ps1') -Value "Describe 'Empty' { It 'runs' { `$null = Get-Widget } }"
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'New weak It \(no-assertion\): unit/A\.Tests\.ps1:\d+ :: Empty > runs'
    }

    It 'fails when a weak It name occurs more often than the baseline allows' {
        $root = New-Suite 'dup' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        $copy = $script:BaseFile -replace "It 'returns the id'.*", ''
        Microsoft.PowerShell.Management\Add-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/A.Tests.ps1') -Value $copy
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'New weak It \(weak-only\): unit/A\.Tests\.ps1:\d+ :: Widget > output > returns something'
    }

    It 'accepts a new It that makes a real assertion' {
        $root = New-Suite 'new-strong' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/B.Tests.ps1') -Encoding UTF8 -Value @'
Describe 'Gadget' { It 'counts' { (Get-Gadget).Count | Should -BeGreaterOrEqual 1 } }
'@
        (Invoke-Ratchet $root).ExitCode | Should -Be 0
    }

    It 'reports a stale entry when a weak It is fixed, so the baseline only goes down' {
        $root = New-Suite 'stale' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/A.Tests.ps1') -Encoding UTF8 -Value ($script:BaseFile -replace 'Should -Not -BeNullOrEmpty', 'Should -HaveCount 1')
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'Stale baseline entry \(now 0, baseline 1\): unit/A\.Tests\.ps1 :: Widget > output > returns something'
        (Invoke-Ratchet $root -Update).ExitCode | Should -Be 0
        (Invoke-Ratchet $root).ExitCode | Should -Be 0
    }

    It 'fails when a test file does not parse' {
        $root = New-Suite 'parse' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/Broken.Tests.ps1') -Encoding UTF8 -Value "Describe 'x' { It 'y' { "
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'Parse error in unit/Broken\.Tests\.ps1'
    }

    It 'fails when the baseline total disagrees with its entries' {
        $root = New-Suite 'tamper' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        $baselineFile = Microsoft.PowerShell.Management\Join-Path $root 'baseline.json'
        (Microsoft.PowerShell.Management\Get-Content -LiteralPath $baselineFile -Raw) -replace '"total": 1', '"total": 5' | Microsoft.PowerShell.Management\Set-Content -LiteralPath $baselineFile -Encoding UTF8
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'Baseline is inconsistent: total is 5 but its entries sum to 1'
    }

    It 'fails when the baseline is missing' {
        $root = New-Suite 'no-baseline' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'baseline not found'
    }

    It 'fails when no test files are found' {
        $root = New-Suite 'empty' @{ 'unit/readme.txt' = 'no tests here' }
        $result = Invoke-Ratchet $root -Update
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'No \*\.Tests\.ps1 files'
    }
}

Describe 'Test-WeakIt.ps1 classification' {
    BeforeAll {
        $root = New-Suite 'classify' @{ 'unit/C.Tests.ps1' = @'
Describe 'D' {
    Context 'weak' {
        It 'w-notnullorempty' { $x | Should -Not -BeNullOrEmpty }
        It 'w-notnull' { $x | Should -Not -BeNull }
        It 'w-notthrow' { { 1 } | Should -Not -Throw }
        It 'w-oftype' { $x | Should -BeOfType [string] }
        It 'w-ge-zero' { $x | Should -BeGreaterOrEqual 0 }
        It 'w-mixed-weak' { $x | Should -Not -BeNullOrEmpty; $x | Should -BeOfType [int] }
        It 'w-none' { Mock Get-Thing { throw 'boom' }; $null = Get-Thing }
        It -Skip 'w-after-switch' { }
    }
    Context 'strong' {
        It 's-be' { $x | Should -Be 1 }
        It 's-ge-one' { $x | Should -BeGreaterOrEqual 1 }
        It 's-invoke' { Should -Invoke Get-Thing -Times 1 -Exactly }
        It 's-assert-mockcalled' { Assert-MockCalled Get-Thing -Times 1 }
        It 's-throw' { { 1 } | Should -Throw }
        It 's-not-be' { $x | Should -Not -Be 3 }
        It 's-weak-plus-strong' { $x | Should -Not -BeNullOrEmpty; $x.Id | Should -Be 2 }
    }
}
'@ }
        # A child process (scriptblock form returns deserialized objects), so global
        # stubs leaked by earlier test files cannot shadow the cmdlets the ratchet uses.
        $script:Classified = @(& $script:HostExe -NoProfile -NonInteractive -Command {
                param($Script, $Root)
                & $Script -TestRoot $Root -PassThru
            } -args $script:RatchetScript, $root)
    }

    It 'flags exactly the weak and assertion-free Its' {
        $names = @($script:Classified | ForEach-Object { ($_.Path -split ' > ')[-1] } | Sort-Object)
        $names -join ',' | Should -Be 'w-after-switch,w-ge-zero,w-mixed-weak,w-none,w-notnull,w-notnullorempty,w-notthrow,w-oftype'
    }

    It 'gives the reason and the full Describe > Context > It path' {
        $none = $script:Classified | Where-Object { $_.Path -eq 'D > weak > w-none' }
        $none.Reason | Should -Be 'no-assertion'
        $none.File | Should -Be 'unit/C.Tests.ps1'
        ($script:Classified | Where-Object { $_.Path -eq 'D > weak > w-oftype' }).Reason | Should -Be 'weak-only'
    }
}

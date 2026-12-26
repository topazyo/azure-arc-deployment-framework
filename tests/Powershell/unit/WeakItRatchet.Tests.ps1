# Tests for tests/Powershell/_support/Test-WeakIt.ps1 (AR-81). Every case builds a
# small suite under TestDrive and runs the ratchet in a child process, so exit codes
# are the ones CI sees. The fixture Its live in here-strings and are never run.
# Cmdlets are module-qualified: an earlier file in the run (Validation.Tests.ps1)
# replaces New-Item, Add-Content, Test-Path and others with global functions.

BeforeAll {
    $script:RatchetScript = (Microsoft.PowerShell.Management\Resolve-Path (Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\_support\Test-WeakIt.ps1')).ProviderPath
    $script:HostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

    function Invoke-Ratchet {
        param([string]$Root, [switch]$Update, [string]$Base)
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:RatchetScript,
            '-TestRoot', $Root, '-BaselinePath', (Microsoft.PowerShell.Management\Join-Path $Root 'baseline.json'))
        if ($Update) { $arguments += '-Update' }
        if ($Base) { $arguments += @('-BaseBaselinePath', $Base) }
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

    It 'fails when the baseline has no files object' {
        $root = New-Suite 'invalid' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'baseline.json') -Encoding UTF8 -Value '{ "comment": "x" }'
        $result = Invoke-Ratchet $root
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match "is not valid: it has no 'files' object"
    }

    It 'fails when -Update admitted a new weak It that the base baseline does not have' {
        $root = New-Suite 'raised' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        $base = Microsoft.PowerShell.Management\Join-Path $TestDrive 'raised-base.json'
        Microsoft.PowerShell.Management\Copy-Item -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'baseline.json') -Destination $base
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/B.Tests.ps1') -Encoding UTF8 -Value @'
Describe 'Gadget' { It 'has a type' { Get-Gadget | Should -HaveType [object] } }
'@
        (Invoke-Ratchet $root -Update).ExitCode | Should -Be 0
        (Invoke-Ratchet $root).ExitCode | Should -Be 0
        $result = Invoke-Ratchet $root -Base $base
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'Baseline raised \(base 0, now 1\): unit/B\.Tests\.ps1 :: Gadget > has a type'
    }

    It 'accepts a baseline that is lower than the base baseline' {
        $root = New-Suite 'lowered' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        $base = Microsoft.PowerShell.Management\Join-Path $TestDrive 'lowered-base.json'
        Microsoft.PowerShell.Management\Copy-Item -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'baseline.json') -Destination $base
        Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $root 'unit/A.Tests.ps1') -Encoding UTF8 -Value ($script:BaseFile -replace 'Should -Not -BeNullOrEmpty', 'Should -HaveCount 1')
        (Invoke-Ratchet $root -Update).ExitCode | Should -Be 0
        $result = Invoke-Ratchet $root -Base $base
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'Weak-It ratchet: 0 weak It\(s\).*does not exceed the base baseline'
    }

    It 'fails when the base baseline is missing' {
        $root = New-Suite 'no-base' @{ 'unit/A.Tests.ps1' = $script:BaseFile }
        $null = Invoke-Ratchet $root -Update
        $result = Invoke-Ratchet $root -Base (Microsoft.PowerShell.Management\Join-Path $TestDrive 'absent.json')
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'baseline not found: .*absent\.json'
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
        It -Tag 'x' 'w-tag-first' { }
        It 'w-havetype' { $x | Should -HaveType [string] }
        It 'w-ge-alias' { $x | Should -GE 0 }
        It 'w-ge-paren' { $x | Should -BeGreaterOrEqual (0) }
        It 'w-ge-expected' { $x | Should -BeGreaterOrEqual -ExpectedValue 0 }
    }
    Context 'strong' {
        It 's-be' { $x | Should -Be 1 }
        It 's-ge-one' { $x | Should -BeGreaterOrEqual 1 }
        It 's-invoke' { Should -Invoke Get-Thing -Times 1 -Exactly }
        It 's-assert-mockcalled' { Assert-MockCalled Get-Thing -Times 1 }
        It 's-throw' { { 1 } | Should -Throw }
        It 's-not-be' { $x | Should -Not -Be 3 }
        It 's-weak-plus-strong' { $x | Should -Not -BeNullOrEmpty; $x.Id | Should -Be 2 }
        It 's-ge-alias-two' { $x | Should -GE 2 }
        It 's-weak-plus-mockcalled' { $x | Should -Not -BeNull; Assert-MockCalled Get-Thing -Times 1 }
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
        [string[]]$names = @($script:Classified | ForEach-Object { ($_.Path -split ' > ')[-1] })
        [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
        $names -join ',' | Should -Be 'w-after-switch,w-ge-alias,w-ge-expected,w-ge-paren,w-ge-zero,w-havetype,w-mixed-weak,w-none,w-notnull,w-notnullorempty,w-notthrow,w-oftype,w-tag-first'
    }

    It 'gives the reason and the full Describe > Context > It path' {
        $none = $script:Classified | Where-Object { $_.Path -eq 'D > weak > w-none' }
        $none.Reason | Should -Be 'no-assertion'
        $none.File | Should -Be 'unit/C.Tests.ps1'
        ($script:Classified | Where-Object { $_.Path -eq 'D > weak > w-oftype' }).Reason | Should -Be 'weak-only'
        ($script:Classified | Where-Object { $_.Path -eq 'D > weak > w-tag-first' }).Reason | Should -Be 'no-assertion'
    }
}

Describe 'Test-WeakIt.ps1 and assertions in helper functions' {
    BeforeAll {
        # A-Other.Tests.ps1 is read before Helper.Tests.ps1, which calls its helper.
        $script:HelperFile = @'
Describe 'D' {
    BeforeAll {
        class Checker { [void] AssertOne() { 1 | Should -Be 1 } }
        function Assert-Strong { param($x) $x | Should -Be 1 }
        function Assert-Weak { param($x) $x | Should -Not -BeNullOrEmpty }
        function Assert-Outer { param($x) Assert-Middle $x }
        function Assert-Middle { param($x) Assert-Strong $x }
        function Assert-Mocked { Should -Invoke Get-Date -Times 1 }
        function Get-Plain { 1 }
        function script:Assert-Scoped { param($x) $x | Should -Be 1 }
    }
    It 'strong helper' { Assert-Strong 1 }
    It 'strong helper in another letter case' { assert-strong 1 }
    It 'strong helper called after another function' { Get-Plain; Assert-Strong 1 }
    It 'helper reached through two others' { Assert-Outer 1 }
    It 'Should -Invoke in a helper' { Assert-Mocked }
    It 'helper defined with a prefix' { Assert-Scoped 1 }
    It 'call with script:' { script:Assert-Strong 1 }
    It 'call with Global:' { Global:Assert-Strong 1 }
    It 'call with local:' { local:Assert-Strong 1 }
    It 'call with private:' { private:Assert-Strong 1 }
    It 'weak inline assertion beside a strong helper' { 1 | Should -Not -BeNullOrEmpty; Assert-Strong 1 }
    It 'strong helper called only in a mock body' { Mock Get-Date { Assert-Strong 1 }; Get-Plain }
    It 'weak helper' { Assert-Weak 1 }
    It 'function without an assertion' { Get-Plain }
    It 'helper name in a string' { 'Assert-Strong 1' }
    It 'command with the name of a class method' { AssertOne }
    It 'helper from another file' { Assert-FromOther 1 }
}
Describe 'First definition' {
    BeforeAll { function Assert-Twice { param($x) $x | Should -Be 1 } }
    It 'name defined twice, the strong one' { Assert-Twice 1 }
}
Describe 'Second definition' {
    BeforeAll { function Global:Assert-Twice { param($x) $x | Should -Not -BeNullOrEmpty } }
    It 'name defined twice, the weak one' { Assert-Twice 1 }
}
'@
        $root = New-Suite 'helpers' @{
            'unit/Helper.Tests.ps1'  = $script:HelperFile
            'unit/A-Other.Tests.ps1' = @'
Describe 'Other' {
    BeforeAll { function Assert-FromOther { param($x) $x | Should -Be 1 } }
    It 'uses its own helper' { Assert-FromOther 1 }
}
'@
        }
        $script:HelperReasons = @{}
        & $script:HostExe -NoProfile -NonInteractive -Command {
            param($Script, $Root)
            & $Script -TestRoot $Root -PassThru
        } -args $script:RatchetScript, $root | ForEach-Object {
            $script:HelperReasons[($_.Path -split ' > ')[-1]] = $_.Reason
        }
        # A ratchet that failed reports no It, which would look like 'accepted' below.
        $LASTEXITCODE | Should -Be 0
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'strong helper' }
        @{ Case = 'strong helper in another letter case' }
        @{ Case = 'strong helper called after another function' }
        @{ Case = 'helper reached through two others' }
        @{ Case = 'Should -Invoke in a helper' }
        @{ Case = 'helper defined with a prefix' }
        @{ Case = 'call with script:' }
        @{ Case = 'call with Global:' }
        @{ Case = 'call with local:' }
        @{ Case = 'call with private:' }
        @{ Case = 'weak inline assertion beside a strong helper' }
        # A documented limit: whether the call is reached is not known.
        @{ Case = 'strong helper called only in a mock body' }
    ) {
        # Without this, a case name that is not in the fixture would pass below.
        $script:HelperFile.Contains("It '$Case' {") | Should -BeTrue
        $script:HelperReasons.ContainsKey($Case) | Should -BeFalse
    }

    It 'still reports <Case> as <Reason>' -ForEach @(
        @{ Case = 'weak helper'; Reason = 'weak-only' }
        @{ Case = 'function without an assertion'; Reason = 'no-assertion' }
        @{ Case = 'helper name in a string'; Reason = 'no-assertion' }
        @{ Case = 'command with the name of a class method'; Reason = 'no-assertion' }
        @{ Case = 'helper from another file'; Reason = 'no-assertion' }
        @{ Case = 'name defined twice, the strong one'; Reason = 'no-assertion' }
        @{ Case = 'name defined twice, the weak one'; Reason = 'no-assertion' }
    ) {
        $script:HelperReasons[$Case] | Should -Be $Reason
    }

    It 'follows a helper that calls itself, and ends' {
        $root = New-Suite 'recursive' @{
            'baseline.json'    = '{ "files": {} }'
            'unit/R.Tests.ps1' = @'
Describe 'D' {
    BeforeAll { function Assert-Loop { param($x) if ($x) { Assert-Loop $false }; 1 | Should -Be 1 } }
    It 'recursive helper' { Assert-Loop $true }
}
'@
        }
        # Not Invoke-Ratchet: a script that follows the helper for ever must fail this
        # row, not hang the run.
        $start = [System.Diagnostics.ProcessStartInfo]::new($script:HostExe)
        $start.Arguments = '-NoProfile -NonInteractive -File "{0}" -TestRoot "{1}" -BaselinePath "{2}"' -f
            $script:RatchetScript, $root, (Microsoft.PowerShell.Management\Join-Path $root 'baseline.json')
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $child = [System.Diagnostics.Process]::Start($start)
        $output = $child.StandardOutput.ReadToEndAsync()
        if (-not $child.WaitForExit(60000)) {
            $child.Kill()
            throw 'Test-WeakIt.ps1 did not end within 60 seconds.'
        }
        $child.ExitCode | Should -Be 0
        $output.Result | Should -Match 'Weak-It ratchet: 0 weak It\(s\)'
    }
}

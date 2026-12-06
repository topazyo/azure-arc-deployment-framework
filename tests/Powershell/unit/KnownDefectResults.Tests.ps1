# Tests for tests/Powershell/_support/Test-KnownDefectResults.ps1 (PR-112), the
# KnownDefect message check CI runs on the tagged tests' NUnit XML. Every case
# writes its result XML and manifest under TestDrive and runs the check in a
# child process, so exit codes are the ones CI sees. The real-Pester rows run
# Pester 5.7.1 in a child process over fixture files written under TestDrive,
# outside this suite's discovery. Cmdlets are module-qualified: an earlier file
# in the run (Validation.Tests.ps1) replaces New-Item, Set-Content and others
# with global functions.

BeforeAll {
    $script:Checker = (Microsoft.PowerShell.Management\Resolve-Path (Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\_support\Test-KnownDefectResults.ps1')).ProviderPath
    $script:HostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

    function Invoke-KdCheck {
        param([string]$Results, [string]$Manifest)
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:Checker, '-ResultPath', $Results)
        if ($Manifest) { $arguments += @('-ManifestPath', $Manifest) }
        $output = & $script:HostExe @arguments 2>&1 | Microsoft.PowerShell.Utility\Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }

    # NUnit 2.5 shape that Pester 5.7.1 writes (pr112-probe-shapes.out): each
    # case is @{ name; result; message } and message $null means no element.
    function New-KdResults {
        param([string]$Name, [object[]]$Cases = @())
        $doc = [System.Xml.XmlDocument]::new()
        $root = $doc.AppendChild($doc.CreateElement('test-results'))
        $root.SetAttribute('total', [string]$Cases.Count)
        $suite = $root.AppendChild($doc.CreateElement('test-suite'))
        $suite.SetAttribute('type', 'TestFixture')
        $suite.SetAttribute('name', 'Pester')
        $results = $suite.AppendChild($doc.CreateElement('results'))
        foreach ($case in $Cases) {
            $node = $results.AppendChild($doc.CreateElement('test-case'))
            $node.SetAttribute('name', $case.name)
            $node.SetAttribute('result', $case.result)
            $node.SetAttribute('executed', 'True')
            if ($null -ne $case.message) {
                $failure = $node.AppendChild($doc.CreateElement('failure'))
                $message = $failure.AppendChild($doc.CreateElement('message'))
                $null = $message.AppendChild($doc.CreateCDataSection($case.message))
            }
        }
        $path = Microsoft.PowerShell.Management\Join-Path $TestDrive "$Name.xml"
        $doc.Save($path)
        return $path
    }

    function New-KdManifest {
        param([string]$Name, [string]$Json)
        $path = Microsoft.PowerShell.Management\Join-Path $TestDrive "$Name.json"
        [System.IO.File]::WriteAllText($path, $Json, [System.Text.UTF8Encoding]::new($false))
        return $path
    }

    $script:Pin = @{ name = 'KD.pins'; result = 'Failure'; message = "Expected 'fixed', but got 'actual'." }
    $script:PinManifest = '{ "markers": [ { "test": "KD.pins", "message": "but got .actual" } ] }'
}

Describe 'Test-KnownDefectResults.ps1 on result files' {
    It 'passes an empty run against an empty manifest' {
        $r = Invoke-KdCheck (New-KdResults 'empty') (New-KdManifest 'empty' '{ "markers": [] }')
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 0 tagged test\(s\), 0 marker\(s\)'
    }

    It 'passes a tagged test that fails with its marker''s message' {
        $r = Invoke-KdCheck (New-KdResults 'match' @($script:Pin)) (New-KdManifest 'match' $script:PinManifest)
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 1 tagged test\(s\), 1 marker\(s\)'
    }

    It 'accepts a marker that names its defect' {
        $json = '{ "markers": [ { "test": "KD.pins", "message": "but got .actual", "defect": "AR-99, fixed by PR-99" } ] }'
        $r = Invoke-KdCheck (New-KdResults 'defect' @($script:Pin)) (New-KdManifest 'defect' $json)
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 1 tagged test\(s\), 1 marker\(s\)'
    }

    It 'fails a tagged test whose message does not match its marker' {
        $case = @{ name = 'KD.pins'; result = 'Failure'; message = 'RuntimeException: setup broke' }
        $r = Invoke-KdCheck (New-KdResults 'nomatch' @($case)) (New-KdManifest 'nomatch' $script:PinManifest)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'does not match its marker: KD\.pins :: RuntimeException: setup broke'
    }

    It 'fails a tagged test that has no marker' {
        $r = Invoke-KdCheck (New-KdResults 'nomarker' @($script:Pin)) (New-KdManifest 'nomarker' '{ "markers": [] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'has no marker in known-defects\.json: KD\.pins'
    }

    It 'fails a marker that names no tagged test when <label>' -ForEach @(
        @{ label = 'another test ran'; cases = @(@{ name = 'KD.other'; result = 'Failure'; message = 'but got actual' }) }
        @{ label = 'no test ran'; cases = @() }
    ) {
        $json = '{ "markers": [ { "test": "KD.pins", "message": "x" }, { "test": "KD.other", "message": "but got" } ] }'
        if ($cases.Count -eq 0) { $json = '{ "markers": [ { "test": "KD.pins", "message": "x" } ] }' }
        $r = Invoke-KdCheck (New-KdResults "orphan-$($cases.Count)" $cases) (New-KdManifest "orphan-$($cases.Count)" $json)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Marker names no tagged test: KD\.pins'
    }

    It 'fails a tagged test that ended <result>' -ForEach @(
        @{ result = 'Success' }, @{ result = 'Ignored' }, @{ result = 'Inconclusive' }
    ) {
        $case = @{ name = 'KD.pins'; result = $result; message = $null }
        $r = Invoke-KdCheck (New-KdResults "ended-$result" @($case)) (New-KdManifest "ended-$result" $script:PinManifest)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "KnownDefect test did not fail: KD\.pins \[$result\]"
    }

    It 'matches the marker case-sensitively' {
        $case = @{ name = 'KD.pins'; result = 'Failure'; message = 'the defect' }
        $r = Invoke-KdCheck (New-KdResults 'regexcase' @($case)) (New-KdManifest 'regexcase' '{ "markers": [ { "test": "KD.pins", "message": "Defect" } ] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'does not match its marker: KD\.pins'
    }

    It 'compares test names case-sensitively' {
        $r = Invoke-KdCheck (New-KdResults 'namecase' @($script:Pin)) (New-KdManifest 'namecase' '{ "markers": [ { "test": "kd.PINS", "message": "but got" } ] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'has no marker in known-defects\.json: KD\.pins'
        $r.Output | Should -Match 'Marker names no tagged test: kd\.PINS'
    }

    It 'fails when the result file is <label>' -ForEach @(
        @{ label = 'missing'; content = $null }
        @{ label = 'not XML'; content = 'not xml' }
        @{ label = 'another XML document'; content = '<other/>' }
    ) {
        $path = Microsoft.PowerShell.Management\Join-Path $TestDrive "results-$($label -replace ' ', '-').xml"
        if ($null -ne $content) { [System.IO.File]::WriteAllText($path, $content) }
        $r = Invoke-KdCheck $path (New-KdManifest "results-$($label -replace ' ', '-')" '{ "markers": [] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Cannot read results: '
    }

    It 'fails when the manifest is <label>' -ForEach @(
        @{ label = 'missing'; json = $null; expect = 'Cannot read manifest: ' }
        @{ label = 'not JSON'; json = '{ markers: '; expect = 'Cannot read manifest: ' }
        @{ label = 'without markers'; json = '{}'; expect = "must hold a 'markers' array" }
        @{ label = 'markers as an object'; json = '{ "markers": {} }'; expect = "must hold a 'markers' array" }
        @{ label = 'markers as a string'; json = '{ "markers": "x" }'; expect = "must hold a 'markers' array" }
        @{ label = 'null'; json = 'null'; expect = "must hold a 'markers' array" }
        @{ label = 'an empty array'; json = '[]'; expect = "must hold a 'markers' array" }
        @{ label = 'empty'; json = ''; expect = "must hold a 'markers' array" }
        @{ label = 'blank'; json = '   '; expect = "must hold a 'markers' array" }
        @{ label = 'keyed Markers'; json = '{ "Markers": [] }'; expect = 'has unknown top-level key(s): Markers' }
        @{ label = 'with another top-level key'; json = '{ "markers": [], "marker": [] }'; expect = 'has unknown top-level key(s): marker' }
    ) {
        $manifest = Microsoft.PowerShell.Management\Join-Path $TestDrive "manifest-$($label -replace ' ', '-').json"
        if ($null -ne $json) { $manifest = New-KdManifest "manifest-$($label -replace ' ', '-')" $json }
        $r = Invoke-KdCheck (New-KdResults "manifest-$($label -replace ' ', '-')") $manifest
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape($expect))
    }

    It 'fails a marker with <label>' -ForEach @(
        @{ label = 'a string entry'; entry = '"KD.pins"'; expect = 'is not an object' }
        @{ label = 'an empty test'; entry = '{ "test": "", "message": "x" }'; expect = "needs non-empty string 'test' and 'message'" }
        @{ label = 'an empty message'; entry = '{ "test": "KD.pins", "message": "" }'; expect = "needs non-empty string 'test' and 'message'" }
        @{ label = 'a number as message'; entry = '{ "test": "KD.pins", "message": 5 }'; expect = "needs non-empty string 'test' and 'message'" }
        @{ label = 'an unknown key'; entry = '{ "test": "KD.pins", "message": "x", "mesage": "y" }'; expect = 'has unknown key(s): mesage' }
        @{ label = 'an invalid regex'; entry = '{ "test": "KD.pins", "message": "([" }'; expect = 'is not a valid regex: KD.pins' }
        @{ label = 'a number as defect'; entry = '{ "test": "KD.pins", "message": "x", "defect": 5 }'; expect = "has a 'defect' that is not a non-empty string" }
        @{ label = 'an empty defect'; entry = '{ "test": "KD.pins", "message": "x", "defect": "" }'; expect = "has a 'defect' that is not a non-empty string" }
        @{ label = 'a key in another case'; entry = '{ "Test": "KD.pins", "message": "x" }'; expect = 'has unknown key(s): Test' }
        @{ label = 'a match-anything regex'; entry = '{ "test": "KD.pins", "message": ".*" }'; expect = 'matches an empty message: KD.pins' }
        @{ label = 'an anchor-only regex'; entry = '{ "test": "KD.pins", "message": "^" }'; expect = 'matches an empty message: KD.pins' }
        @{ label = 'an empty alternative'; entry = '{ "test": "KD.pins", "message": "x|" }'; expect = 'matches an empty message: KD.pins' }
    ) {
        $r = Invoke-KdCheck (New-KdResults "marker-$($label -replace ' ', '-')" @($script:Pin)) (New-KdManifest "marker-$($label -replace ' ', '-')" "{ `"markers`": [ $entry ] }")
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape("Manifest marker 0 $expect"))
    }

    It 'fails two markers for the same test' {
        $json = '{ "markers": [ { "test": "KD.pins", "message": "but got" }, { "test": "KD.pins", "message": "x" } ] }'
        $r = Invoke-KdCheck (New-KdResults 'dup' @($script:Pin)) (New-KdManifest 'dup' $json)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Manifest marker 1 repeats test: KD\.pins'
    }

    It 'lists every problem, not only the first' {
        $cases = @(@{ name = 'KD.a'; result = 'Failure'; message = 'm' }, @{ name = 'KD.b'; result = 'Failure'; message = 'm' })
        $r = Invoke-KdCheck (New-KdResults 'many' $cases) (New-KdManifest 'many' '{ "markers": [] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'has no marker in known-defects\.json: KD\.a'
        $r.Output | Should -Match 'has no marker in known-defects\.json: KD\.b'
        $r.Output | Should -Match 'KnownDefect check: 2 problem\(s\)'
    }

    It 'fails a failure that has no message element' {
        $case = @{ name = 'KD.pins'; result = 'Failure'; message = $null }
        $r = Invoke-KdCheck (New-KdResults 'nomsg' @($case)) (New-KdManifest 'nomsg' $script:PinManifest)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match '(?m)does not match its marker: KD\.pins :: ?\r?$'
    }

    It 'judges every test-case that shares a name with one marker' -ForEach @(
        @{ second = 'Failure'; code = 0; expect = 'KnownDefect check: 2 tagged test\(s\), 1 marker\(s\)' }
        @{ second = 'Success'; code = 1; expect = 'KnownDefect test did not fail: KD\.pins \[Success\]' }
    ) {
        $cases = @($script:Pin, @{ name = 'KD.pins'; result = $second; message = $script:Pin.message })
        $r = Invoke-KdCheck (New-KdResults "samename-$second" $cases) (New-KdManifest "samename-$second" $script:PinManifest)
        $r.ExitCode | Should -Be $code
        $r.Output | Should -Match $expect
    }

    It 'reads a non-ASCII test name from a manifest saved with a byte order mark' {
        $name = "KD.caf$([char]0xE9) $([char]0x2713)"
        $case = @{ name = $name; result = 'Failure'; message = 'boom' }
        $path = Microsoft.PowerShell.Management\Join-Path $TestDrive 'bom.json'
        [System.IO.File]::WriteAllText($path, "{ `"markers`": [ { `"test`": `"$name`", `"message`": `"^boom$`" } ] }", [System.Text.UTF8Encoding]::new($true))
        $r = Invoke-KdCheck (New-KdResults 'bom' @($case)) $path
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 1 tagged test\(s\), 1 marker\(s\)'
    }

    It 'matches a line break in the message with \n' {
        $case = @{ name = 'KD.pins'; result = 'Failure'; message = "Expected 3`r`nBut was 4" }
        $r = Invoke-KdCheck (New-KdResults 'lines' @($case)) (New-KdManifest 'lines' '{ "markers": [ { "test": "KD.pins", "message": "Expected 3\\nBut was 4" } ] }')
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 1 tagged test\(s\), 1 marker\(s\)'
    }

    It 'prints the message excerpt on one line without control characters, cut to 200 characters' {
        # XML 1.0 cannot carry ESC or NUL; tab, LF and the C1 range (U+009B, a
        # one-byte CSI) are the control characters a result file can hold.
        $csi = [char]0x9B
        $case = @{ name = 'KD.pins'; result = 'Failure'; message = "a`tb`nc$($csi)33m " + ('y' * 1000) }
        $r = Invoke-KdCheck (New-KdResults 'ctrl' @($case)) (New-KdManifest 'ctrl' $script:PinManifest)
        $r.ExitCode | Should -Be 1
        $r.Output.Contains([string]$csi) | Should -BeFalse
        $line = @($r.Output -split "`r?`n" | Where-Object { $_ -like '*does not match its marker*' })[0]
        $line | Should -Match ' :: a b c 33m y{190}\.\.\.$'
    }

    It 'prints a test name with a line break on one line, so it cannot start a workflow command' {
        $r = Invoke-KdCheck (New-KdResults 'cmd') (New-KdManifest 'cmd' '{ "markers": [ { "test": "KD.a\n::warning::x", "message": "y" } ] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Marker names no tagged test: KD\.a ::warning::x'
        @($r.Output -split "`r?`n" | Where-Object { $_.StartsWith('::') }).Count | Should -Be 0
    }

    It 'finds a test name with dots and regex characters by exact name' {
        $case = @{ name = 'KD.a [b] (c)'; result = 'Failure'; message = 'boom' }
        $r = Invoke-KdCheck (New-KdResults 'exact' @($case)) (New-KdManifest 'exact' '{ "markers": [ { "test": "KD.a [b] (c)", "message": "^boom$" } ] }')
        $r.ExitCode | Should -Be 0
    }
}

Describe 'Test-KnownDefectResults.ps1 on results Pester writes' {
    BeforeAll {
        $fixtures = @{
            'pin'       = "Describe 'KD fixture' {`n    It 'pins the defect' -Tag 'KnownDefect' { 'actual' | Should -Be 'fixed' }`n    It 'untagged' { 1 | Should -Be 1 }`n}`n"
            'throw'     = "Describe 'KD fixture' {`n    It 'pins the defect' -Tag 'KnownDefect' { throw 'setup broke'; 'actual' | Should -Be 'fixed' }`n}`n"
            'none'      = "Describe 'KD fixture' {`n    It 'untagged' { 1 | Should -Be 1 }`n}`n"
            'beforeall' = "Describe 'KD fixture' {`n    BeforeAll { throw 'setup broke' }`n    It 'pins the defect' -Tag 'KnownDefect' { 'actual' | Should -Be 'fixed' }`n}`n"
            'fixed'     = "Describe 'KD fixture' {`n    It 'pins the defect' -Tag 'KnownDefect' { 'fixed' | Should -Be 'fixed' }`n    It 'skips' -Tag 'KnownDefect' -Skip { 1 | Should -Be 2 }`n}`n"
        }
        $script:Real = Microsoft.PowerShell.Management\Join-Path $TestDrive 'real'
        foreach ($entry in $fixtures.GetEnumerator()) {
            $dir = Microsoft.PowerShell.Management\Join-Path $script:Real $entry.Key
            $null = Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $dir -Force
            [System.IO.File]::WriteAllText((Microsoft.PowerShell.Management\Join-Path $dir 'Fixture.Tests.ps1'), $entry.Value)
        }
        $runner = @'
param([string]$Root)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 5.7.1
foreach ($name in 'pin', 'throw', 'none', 'beforeall', 'fixed') {
    $c = New-PesterConfiguration
    $c.Run.Path = Join-Path (Join-Path $Root $name) 'Fixture.Tests.ps1'
    $c.Output.Verbosity = 'None'
    $c.TestResult.Enabled = $true
    $c.TestResult.OutputFormat = 'NUnitXml'
    $c.TestResult.OutputPath = Join-Path $Root "$name.xml"
    $c.Filter.Tag = 'KnownDefect'
    $null = & { Invoke-Pester -Configuration $c }
}
'@
        $runnerPath = Microsoft.PowerShell.Management\Join-Path $script:Real 'run.ps1'
        [System.IO.File]::WriteAllText($runnerPath, $runner)
        # The child starts in TestDrive, so a relative write cannot reach the
        # checkout. Its output goes to the console only, never into a failure message.
        Microsoft.PowerShell.Management\Push-Location -LiteralPath $script:Real
        try {
            $childOutput = & $script:HostExe -NoProfile -NonInteractive -File $runnerPath -Root $script:Real 2>&1 | Microsoft.PowerShell.Utility\Out-String
        }
        finally {
            Microsoft.PowerShell.Management\Pop-Location
        }
        if ($childOutput.Trim()) { Microsoft.PowerShell.Utility\Write-Host "Fixture runner output:`n$childOutput" }
        $script:RealManifest = New-KdManifest 'real' '{ "markers": [ { "test": "KD fixture.pins the defect", "message": "But was:\\s+''actual''" } ] }'

        function Get-RealResults {
            param([string]$Name, [int]$Cases)
            $path = Microsoft.PowerShell.Management\Join-Path $script:Real "$Name.xml"
            # Premise: the child wrote this result file, with the expected test-cases.
            [xml]$xml = [System.IO.File]::ReadAllText($path)
            @($xml.SelectNodes('//test-case')).Count | Should -Be $Cases
            return $path
        }
    }

    It 'passes the pinned defect, ignoring the untagged test' {
        $r = Invoke-KdCheck (Get-RealResults 'pin' 1) $script:RealManifest
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 1 tagged test\(s\), 1 marker\(s\)'
    }

    It 'fails the same test when it throws before its Should' {
        $r = Invoke-KdCheck (Get-RealResults 'throw' 1) $script:RealManifest
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'does not match its marker: KD fixture\.pins the defect :: RuntimeException: setup broke'
    }

    It 'passes a run that selected no tagged test' {
        $r = Invoke-KdCheck (Get-RealResults 'none' 0) (New-KdManifest 'real-none' '{ "markers": [] }')
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'KnownDefect check: 0 tagged test\(s\), 0 marker\(s\)'
    }

    It 'fails the test when its BeforeAll throws' {
        $r = Invoke-KdCheck (Get-RealResults 'beforeall' 1) $script:RealManifest
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'does not match its marker: KD fixture\.pins the defect :: This test should run but it did not'
    }

    It 'fails tagged tests that passed or were skipped' {
        $r = Invoke-KdCheck (Get-RealResults 'fixed' 2) (New-KdManifest 'real-fixed' '{ "markers": [ { "test": "KD fixture.pins the defect", "message": "But was" }, { "test": "KD fixture.skips", "message": "x" } ] }')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'KnownDefect test did not fail: KD fixture\.pins the defect \[Success\]'
        $r.Output | Should -Match 'KnownDefect test did not fail: KD fixture\.skips \[Ignored\]'
    }
}

Describe 'CI KnownDefect step' {
    It 'runs the message check on the KnownDefect results and fails on its exit code' {
        $ci = [System.IO.File]::ReadAllText((Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\..\..\.github\workflows\ci.yml'))
        $step = [regex]::Match($ci, '(?s)- name: Verify KnownDefect tests still fail.*?(?=\r?\n      - name: )').Value
        # In order, uncommented: exit code preset, the check, its exit-code test, and
        # the step's last statement 'exit 0'; no 'exit 0' before the check.
        $wiring = [regex]::Match($step, '(?ms)^\s+\$global:LASTEXITCODE = 1\s*\r?\n\s+pwsh -NoProfile -NonInteractive -File \./tests/Powershell/_support/Test-KnownDefectResults\.ps1 -ResultPath test-results-ps-known-defect\.xml\s*\r?\n\s+if \(\$LASTEXITCODE -ne 0\) \{[^}]*exit 1\s*\}.*\r?\n\s+exit 0\s*\z')
        $wiring.Success | Should -BeTrue
        $step.Substring(0, $wiring.Index) | Should -Not -Match '(?m)^\s+exit 0\b'
        @([regex]::Matches($step, '(?m)^\s+if:')).Count | Should -Be 1
        $step | Should -Match '(?m)^\s+if: \$\{\{ !cancelled\(\) \}\}\s*$'
        $step | Should -Not -Match 'notFailing'
        $step | Should -Match '\$result\.FailedBlocksCount -gt 0 -or \$result\.FailedContainersCount -gt 0'
        $step | Should -Not -Match 'continue-on-error'
    }
}

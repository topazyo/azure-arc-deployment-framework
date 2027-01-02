# Get-PredictiveInsights and the engine's stderr (AR-47, PR-54; AGENTS section 8 S8.5, decision D-6).
# stderr is text for the log and the error message and is never parsed as JSON. Each line is trimmed
# and loses its control characters; at most the last 100 non-blank lines are logged per call, one
# entry each, after one entry counting the lines skipped: at Verbose after a usable result, at Error
# when the exit code is not 0 or stdout is empty or not JSON. A run with a non-zero exit code throws
# its exit code, the CorrelationId and the last 1000 characters of the lines joined by spaces (a cut
# that splits a character pair drops the stray half). A python stub stands in for
# invoke_ai_engine.py and writes given bytes to stderr and stdout and exits with a given code.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
    Import-Module (Join-Path $script:RepoRoot 'src\Powershell\AzureArcFramework.psd1') -Force

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'Stderr tests need python.exe on PATH (outside WindowsApps).' }

    # One stub per row, in its own directory: it copies stderr.bin to stderr byte for byte, writes
    # stdout.txt to stdout and exits with the code written into it. The module reads stderr in the
    # shell's default encoding, which is ANSI on Windows PowerShell 5.1. -Utf8 is for a row whose stderr is not
    # ASCII: on 5.1 the stub then starts stderr with a byte order mark, so that it is read as UTF-8 there too.
    # PowerShell 7 gets no mark, so those rows still show that it reads plain UTF-8.
    function New-StubEngine {
        param(
            [Parameter(Mandatory)][string]$Name,
            [AllowEmptyString()][string]$Stderr = '',
            [AllowEmptyString()][string]$Stdout = '{"ok": true}',
            [int]$ExitCode = 0,
            [switch]$Utf8
        )
        $dir = Join-Path $TestDrive $Name
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $noMark = [System.Text.UTF8Encoding]::new($false)
        $mark = $Utf8.IsPresent -and $PSVersionTable.PSEdition -eq 'Desktop'
        [System.IO.File]::WriteAllText((Join-Path $dir 'stderr.bin'), $Stderr, [System.Text.UTF8Encoding]::new($mark))
        [System.IO.File]::WriteAllText((Join-Path $dir 'stdout.txt'), $Stdout, $noMark)
        $py = Join-Path $dir 'invoke_ai_engine.py'
        Set-Content -Path $py -Encoding ascii -Value @(
            'import os, sys'
            'here = os.path.dirname(os.path.abspath(__file__))'
            'with open(os.path.join(here, "stderr.bin"), "rb") as f:'
            '    sys.stderr.buffer.write(f.read())'
            'sys.stderr.flush()'
            'with open(os.path.join(here, "stdout.txt"), encoding="utf-8") as f:'
            '    sys.stdout.write(f.read())'
            "sys.exit($ExitCode)"
        )
        $py
    }

    function Get-StubCall {
        param([string]$Script, [string]$Cid)
        @{
            ServerName       = 'SRV01'
            PythonExecutable = $script:Python
            ScriptPath       = $Script
            CorrelationId    = $Cid
            TimeoutSeconds   = 60
            MaxRetries       = 0
        }
    }

    # The entries logged for stderr, in order (Write-Log is mocked in each Describe).
    function Get-StderrEntry {
        @($script:Logged | Where-Object { $_.Message.StartsWith('AI Engine stderr (CorrelationId: ', [System.StringComparison]::Ordinal) })
    }

    # One JSON string per list, so `Format-Lines $got | Should -BeExactly (Format-Lines $want)` compares the
    # count and every element exactly, a failure shows both lists, and a control character is escaped.
    function Format-Lines {
        param($Lines)
        ConvertTo-Json -Compress -InputObject @(@($Lines) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    }

    # Three lines that read like the engine's: a log line, then error JSON as emit_error writes it.
    $script:EngineLike = "2026-12-07 10:00:00,000 - Engine - INFO - engine log line`r`n{`r`n    `"error`": `"ValidationError`",`r`n    `"message`": `"bad thing`"`r`n}`r`n"
    $script:EngineLikeJoined = '2026-12-07 10:00:00,000 - Engine - INFO - engine log line { "error": "ValidationError", "message": "bad thing" }'
}

Describe 'Get-PredictiveInsights: engine stderr on a failed run' {
    BeforeEach {
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log -ModuleName $script:ModuleName { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message }) }
    }

    It 'throws the exit code, the CorrelationId and the stderr lines joined by spaces' {
        $call = Get-StubCall (New-StubEngine -Name 'f1' -Stderr $script:EngineLike -ExitCode 2) 'cid-f1'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly "AI Engine script failed with exit code 2 (CorrelationId: cid-f1): $script:EngineLikeJoined"
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 6 -Exactly
    }

    It 'logs each stderr line at Error, tagged with the CorrelationId, in order' {
        $call = Get-StubCall (New-StubEngine -Name 'f2' -Stderr $script:EngineLike -ExitCode 2) 'cid-f2'
        { Get-PredictiveInsights @call } | Should -Throw
        $entries = Get-StderrEntry
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines @(
                'AI Engine stderr (CorrelationId: cid-f2): 2026-12-07 10:00:00,000 - Engine - INFO - engine log line'
                'AI Engine stderr (CorrelationId: cid-f2): {'
                'AI Engine stderr (CorrelationId: cid-f2): "error": "ValidationError",'
                'AI Engine stderr (CorrelationId: cid-f2): "message": "bad thing"'
                'AI Engine stderr (CorrelationId: cid-f2): }'
            ))
        Format-Lines $entries.Level | Should -BeExactly (Format-Lines @('Error', 'Error', 'Error', 'Error', 'Error'))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 6 -Exactly
    }

    It 'writes no raw stderr to the verbose stream' {
        Mock Write-Verbose -ModuleName $script:ModuleName { }
        $call = Get-StubCall (New-StubEngine -Name 'f1v' -Stderr $script:EngineLike -ExitCode 2) 'cid-f1v'
        { Get-PredictiveInsights @call } | Should -Throw
        # Positive control: the mock sees the function's own verbose lines.
        Should -Invoke Write-Verbose -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Message -like 'Executing: *' }
        Should -Invoke Write-Verbose -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Message -like '*ValidationError*' }
    }

    It 'never passes stderr to ConvertFrom-Json' {
        Mock ConvertFrom-Json -ModuleName $script:ModuleName { $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json }
        $call = Get-StubCall (New-StubEngine -Name 'f3' -Stderr $script:EngineLike -ExitCode 2) 'cid-f3'
        { Get-PredictiveInsights @call } | Should -Throw
        Should -Invoke ConvertFrom-Json -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'ends the message after the CorrelationId when stderr holds only blank lines' {
        $call = Get-StubCall (New-StubEngine -Name 'f4' -Stderr "`r`n   `r`n`t`r`n" -ExitCode 3) 'cid-f4'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 3 (CorrelationId: cid-f4).'
        @(Get-StderrEntry).Count | Should -Be 0
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'ends the message after the CorrelationId when stderr holds only an escape sequence and a bell' {
        $stderr = "$([char]27)[0m`r`n$([char]7)`r`n"
        $call = Get-StubCall (New-StubEngine -Name 'f4b' -Stderr $stderr -ExitCode 4) 'cid-f4b'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        [bool]($err.Exception.Message -match '[\x00-\x1f\x7f-\x9f]') | Should -BeFalse -Because 'the message keeps no control character'
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 4 (CorrelationId: cid-f4b).'
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'logs the last 100 of 150 lines at Error after a count entry, and the tail comes from all 150' {
        $lines = foreach ($i in 1..150) { 'line {0:d3}' -f $i }
        $call = Get-StubCall (New-StubEngine -Name 'c4' -Stderr (($lines -join "`r`n") + "`r`n") -ExitCode 1) 'cid-c4'
        $joined = $lines -join ' '
        $joined.Length | Should -Be 1349 -Because 'all 150 lines joined; the last 100 alone join to 899, under the limit'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-c4): ...' + $joined.Substring(349))
        $entries = Get-StderrEntry
        $want = @('AI Engine stderr (CorrelationId: cid-c4): 50 earlier line(s) not logged') +
            @(foreach ($i in 51..150) { 'AI Engine stderr (CorrelationId: cid-c4): line {0:d3}' -f $i })
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines $want)
        @($entries | Where-Object { $_.Level -cne 'Error' }).Count | Should -Be 0
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 102 -Exactly
    }

    It 'keeps the last 1000 characters of a longer stderr, after ...' {
        $lines = foreach ($i in 1..40) { 'line {0:d2} {1}' -f $i, ('x' * 40) }
        $call = Get-StubCall (New-StubEngine -Name 'f5' -Stderr (($lines -join "`r`n") + "`r`n") -ExitCode 1) 'cid-f5'
        $joined = $lines -join ' '
        $joined.Length | Should -BeGreaterThan 1000 -Because 'the row needs a stderr longer than the limit'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-f5): ...' + $joined.Substring($joined.Length - 1000))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 41 -Exactly
    }

    It 'keeps a stderr of exactly 1000 characters whole' {
        $call = Get-StubCall (New-StubEngine -Name 'f6' -Stderr ('Z' + ('a' * 999) + "`r`n") -ExitCode 1) 'cid-f6'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-f6): Z' + ('a' * 999))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'cuts a stderr of 1001 characters to its last 1000, after ...' {
        $call = Get-StubCall (New-StubEngine -Name 'f7' -Stderr ('ZY' + ('a' * 999) + "`r`n") -ExitCode 1) 'cid-f7'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-f7): ...Y' + ('a' * 999))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'drops the half of a character pair that the 1000-character cut splits' {
        $pair = [char]::ConvertFromUtf32(0x1F600)
        $call = Get-StubCall (New-StubEngine -Name 'f9' -Stderr (('a' * 10) + $pair + ('b' * 999) + "`r`n") -ExitCode 1 -Utf8) 'cid-f9'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        # Boolean first: .NET's XmlWriter refuses a lone surrogate, so a failure message must not carry one.
        [bool]($err.Exception.Message.ToCharArray() | Where-Object { [char]::IsSurrogate($_) }) | Should -BeFalse -Because 'the cut leaves no half pair'
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-f9): ...' + ('b' * 999))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'keeps a single line longer than 1000 characters whole in the log and cuts only the message' {
        $call = Get-StubCall (New-StubEngine -Name 'l1' -Stderr (('q' * 1500) + "`r`n") -ExitCode 1) 'cid-l1'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly ('AI Engine script failed with exit code 1 (CorrelationId: cid-l1): ...' + ('q' * 1000))
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines @('AI Engine stderr (CorrelationId: cid-l1): ' + ('q' * 1500)))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'treats CR-only line endings as one line, the CRs read as spaces' {
        $call = Get-StubCall (New-StubEngine -Name 'r1' -Stderr "progress 1`rprogress 2`rdone`r`n" -ExitCode 1) 'cid-r1'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine script failed with exit code 1 (CorrelationId: cid-r1): progress 1 progress 2 done'
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines @('AI Engine stderr (CorrelationId: cid-r1): progress 1 progress 2 done'))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'removes escape sequences and control characters from the message and the log' {
        $esc = [char]27
        # Each end of the removed class (U+0000, U+001F, U+007F, U+009F, U+FFFE, U+FFFF) and, kept,
        # U+00A0 and '~'.
        $line = "a$esc[33mwarn$esc[0m`tb$([char]7)c$([char]0x9b)d$([char]0)e$([char]0x1f)f$([char]0x7f)g$([char]0x9f)h$([char]0xa0)i~j$([char]0xfffe)k$([char]0xffff)l"
        $kept = 'awarn b c d e f g h' + [char]0xa0 + 'i~j k l'
        $call = Get-StubCall (New-StubEngine -Name 'f8' -Stderr ($line + "`r`n") -ExitCode 1 -Utf8) 'cid-f8'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        # Booleans first, and lists as JSON: a failing row must not carry a control character into
        # Pester's result XML.
        [bool]($err.Exception.Message -match '[\x00-\x1f\x7f-\x9f\ufffe\uffff]') | Should -BeFalse -Because 'the message keeps no control character, U+FFFE or U+FFFF'
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines @("AI Engine stderr (CorrelationId: cid-f8): $kept"))
        $err.Exception.Message | Should -BeExactly "AI Engine script failed with exit code 1 (CorrelationId: cid-f8): $kept"
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }
}

Describe 'Get-PredictiveInsights: engine stderr on a successful run' {
    BeforeEach {
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log -ModuleName $script:ModuleName { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message }) }
    }

    It 'returns the insights and logs each stderr line at Verbose' {
        $call = Get-StubCall (New-StubEngine -Name 's1' -Stderr "first log line`r`nsecond log line`r`n") 'cid-s1'
        $r = Get-PredictiveInsights @call
        $r.ok | Should -BeTrue
        $entries = Get-StderrEntry
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines @(
                'AI Engine stderr (CorrelationId: cid-s1): first log line'
                'AI Engine stderr (CorrelationId: cid-s1): second log line'
            ))
        Format-Lines $entries.Level | Should -BeExactly (Format-Lines @('Verbose', 'Verbose'))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'logs no entry for blank or whitespace-only stderr lines' {
        $call = Get-StubCall (New-StubEngine -Name 'b1' -Stderr "one`r`n`r`n   `r`n`ttwo`r`n") 'cid-b1'
        $null = Get-PredictiveInsights @call
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines @(
                'AI Engine stderr (CorrelationId: cid-b1): one'
                'AI Engine stderr (CorrelationId: cid-b1): two'
            ))
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'returns the insights with one warning when logging the stderr fails' {
        Mock Write-Log -ModuleName $script:ModuleName { throw 'log boom' }
        Mock Write-Warning -ModuleName $script:ModuleName { }
        $call = Get-StubCall (New-StubEngine -Name 's4' -Stderr "first log line`r`nsecond log line`r`n") 'cid-s4'
        $r = Get-PredictiveInsights @call
        $r.ok | Should -BeTrue
        Should -Invoke Write-Warning -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Message -ceq 'AI Engine stderr could not be logged (CorrelationId: cid-s4): log boom'
        }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'logs nothing for an empty stderr' {
        $call = Get-StubCall (New-StubEngine -Name 's2') 'cid-s2'
        $r = Get-PredictiveInsights @call
        $r.ok | Should -BeTrue
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'calls ConvertFrom-Json once, on stdout, when stderr reads like JSON' {
        Mock ConvertFrom-Json -ModuleName $script:ModuleName { $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json }
        $call = Get-StubCall (New-StubEngine -Name 's3' -Stderr "{`"looks`": `"like json`"}`r`n") 'cid-s3'
        $r = Get-PredictiveInsights @call
        $r.ok | Should -BeTrue
        Should -Invoke ConvertFrom-Json -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'logs only the last 100 of 150 lines, after one entry counting the 50 skipped' {
        $lines = foreach ($i in 1..150) { 'line {0:d3}' -f $i }
        $call = Get-StubCall (New-StubEngine -Name 'c1' -Stderr (($lines -join "`r`n") + "`r`n")) 'cid-c1'
        $null = Get-PredictiveInsights @call
        $entries = Get-StderrEntry
        $want = @('AI Engine stderr (CorrelationId: cid-c1): 50 earlier line(s) not logged') +
            @(foreach ($i in 51..150) { 'AI Engine stderr (CorrelationId: cid-c1): line {0:d3}' -f $i })
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines $want)
        @($entries | Where-Object { $_.Level -cne 'Verbose' }).Count | Should -Be 0
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 101 -Exactly
    }

    It 'logs all 100 lines and no count entry at exactly 100' {
        $lines = foreach ($i in 1..100) { 'line {0:d3}' -f $i }
        $call = Get-StubCall (New-StubEngine -Name 'c2' -Stderr (($lines -join "`r`n") + "`r`n")) 'cid-c2'
        $null = Get-PredictiveInsights @call
        $want = @(foreach ($i in 1..100) { 'AI Engine stderr (CorrelationId: cid-c2): line {0:d3}' -f $i })
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines $want)
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 100 -Exactly
    }

    It 'logs one count entry and the last 100 lines at 101' {
        $lines = foreach ($i in 1..101) { 'line {0:d3}' -f $i }
        $call = Get-StubCall (New-StubEngine -Name 'c3' -Stderr (($lines -join "`r`n") + "`r`n")) 'cid-c3'
        $null = Get-PredictiveInsights @call
        $want = @('AI Engine stderr (CorrelationId: cid-c3): 1 earlier line(s) not logged') +
            @(foreach ($i in 2..101) { 'AI Engine stderr (CorrelationId: cid-c3): line {0:d3}' -f $i })
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines $want)
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 101 -Exactly
    }

    It 'counts only non-blank lines toward the 100: 100 lines among 50 blank ones are all logged' {
        $raw = foreach ($i in 1..100) {
            'line {0:d3}' -f $i
            if ($i % 2 -eq 0) { if ($i % 4 -eq 0) { '   ' } else { '' } }
        }
        @($raw).Count | Should -Be 150 -Because 'the stub writes 100 lines and 50 blank or whitespace-only ones'
        $call = Get-StubCall (New-StubEngine -Name 'c5' -Stderr (($raw -join "`r`n") + "`r`n")) 'cid-c5'
        $null = Get-PredictiveInsights @call
        $want = @(foreach ($i in 1..100) { 'AI Engine stderr (CorrelationId: cid-c5): line {0:d3}' -f $i })
        Format-Lines (Get-StderrEntry).Message | Should -BeExactly (Format-Lines $want)
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 100 -Exactly
    }
}

Describe 'Get-PredictiveInsights: engine stderr when stdout is empty or not JSON' {
    BeforeEach {
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log -ModuleName $script:ModuleName { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message }) }
        # Write-Log is mocked, so a warning could only be a raw one.
        Mock Write-Warning -ModuleName $script:ModuleName { }
    }

    It 'throws "AI Engine returned empty output." and logs stderr at Error with no raw warning' {
        Mock ConvertFrom-Json -ModuleName $script:ModuleName { $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json }
        $call = Get-StubCall (New-StubEngine -Name 'e1' -Stderr "boom line`r`n" -Stdout '') 'cid-e1'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'AI Engine returned empty output.'
        $entries = Get-StderrEntry
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines @('AI Engine stderr (CorrelationId: cid-e1): boom line'))
        Format-Lines $entries.Level | Should -BeExactly (Format-Lines @('Error'))
        Should -Invoke Write-Warning -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke ConvertFrom-Json -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'throws "JSON parsing failed." and logs stderr at Error when stdout is not JSON' {
        # The one ConvertFrom-Json call is the stdout parse.
        Mock ConvertFrom-Json -ModuleName $script:ModuleName { $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json }
        $call = Get-StubCall (New-StubEngine -Name 'p1' -Stderr "boom line`r`n" -Stdout 'not json') 'cid-p1'
        $err = { Get-PredictiveInsights @call } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'JSON parsing failed.'
        $entries = Get-StderrEntry
        Format-Lines $entries.Message | Should -BeExactly (Format-Lines @('AI Engine stderr (CorrelationId: cid-p1): boom line'))
        Format-Lines $entries.Level | Should -BeExactly (Format-Lines @('Error'))
        Should -Invoke ConvertFrom-Json -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 2 -Exactly
    }
}

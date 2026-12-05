# Native-process argument quoting (AR-17 enabler, PR-51). Start-Process joins -ArgumentList
# with spaces and hands the string to CreateProcess unchanged. Get-PredictiveInsights used to
# wrap each value in quotes by hand, so a quote in -ServerName injected arguments
# (`x" --modeldir "C:\evil` reached Python as --modeldir C:\evil) and a trailing backslash in
# -AIModelDirectory swallowed every later argument. ConvertTo-NativeArgumentString quotes for
# the C runtime's argv rules, which python.exe uses. These rows round-trip values through a
# real python.exe and pin the exact bytes; Python is required, so a missing one fails the file.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'NativeArgs tests need python.exe on PATH (outside WindowsApps).' }

    # The echo stands in for invoke_ai_engine.py. Its folder name has a space on purpose, and the
    # path is a real file-system path: Get-PredictiveInsights passes -ScriptPath to Python as given.
    # json.dumps escapes non-ASCII, so the redirect file's code page cannot alter a value.
    $script:EchoDir = Join-Path $TestDrive 'dir with space'
    New-Item -ItemType Directory -Path $script:EchoDir -Force | Out-Null
    $script:Echo = Join-Path $script:EchoDir 'invoke_ai_engine.py'
    Set-Content -Path $script:Echo -Encoding ascii -Value @(
        'import json, sys'
        'sys.stdout.write(json.dumps({"argv0": sys.argv[0], "argv": sys.argv[1:]}))'
    )

    function Invoke-ArgvEcho {
        param([string]$CommandLine)
        $out = Join-Path $TestDrive 'echo-out.txt'
        $err = Join-Path $TestDrive 'echo-err.txt'
        $process = Start-Process -FilePath $script:Python -ArgumentList $CommandLine -NoNewWindow -PassThru -Wait `
            -RedirectStandardOutput $out -RedirectStandardError $err
        $process.ExitCode | Should -Be 0
        $parsed = ConvertFrom-Json -InputObject (Get-Content -Raw -Path $out)
        , @($parsed.argv | ForEach-Object { $_ })
    }

    # One JSON string per argv list, so `Format-Argv $got | Should -BeExactly (Format-Argv $want)`
    # compares the count and every element exactly, and a failure shows both lists.
    function Format-Argv {
        param($Argv)
        ConvertTo-Json -Compress -InputObject @(@($Argv) | ForEach-Object { [string]$_ })
    }

    # Every row starts without the AI test hooks; AI.Integration.Tests.ps1 leaves
    # ARC_AI_FORCE_MOCKS set. Save the caller's values and put them back in AfterAll.
    $script:SavedEnv = @{}
    foreach ($envName in 'ARC_AI_FORCE_MOCKS', 'ARC_AI_FORCE_PYTHON_FAIL', 'PATH') {
        $script:SavedEnv[$envName] = [Environment]::GetEnvironmentVariable($envName, 'Process')
    }
}

AfterAll {
    foreach ($envName in $script:SavedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($envName, $script:SavedEnv[$envName], 'Process')
    }
}

Describe 'ConvertTo-NativeArgumentString' {
    It 'round-trips <Name> through a real Python argv' -ForEach @(
        @{ Name = 'a plain value'; Value = 'SERVER01' }
        @{ Name = 'a path with a space'; Value = 'C:\Program Files\models' }
        @{ Name = 'a trailing backslash'; Value = 'C:\models\' }
        @{ Name = 'two trailing backslashes'; Value = 'C:\models\\' }
        @{ Name = 'an injected option'; Value = 'x" --modeldir "C:\evil' }
        @{ Name = 'a backslash before a quote'; Value = 'a\"b' }
        @{ Name = 'two backslashes before a quote'; Value = 'a\\"b' }
        @{ Name = 'a backslash before a quote and at the end'; Value = 'a\"b\' }
        @{ Name = 'interior backslashes'; Value = 'C:\a\b' }
        @{ Name = 'a JSON object'; Value = '{"cpu_usage":0.75,"name":"a b"}' }
        @{ Name = 'an empty value'; Value = '' }
        @{ Name = 'a lone quote'; Value = '"' }
        @{ Name = 'a lone backslash'; Value = '\' }
        @{ Name = 'a value ending in a quote'; Value = 'a"' }
        @{ Name = 'a tab'; Value = "a`tb" }
        @{ Name = 'a newline'; Value = "a`nb" }
        @{ Name = 'a backslash before a final newline'; Value = "a\`n" }
        @{ Name = 'a percent-delimited name'; Value = '%PATH%' }
        @{ Name = 'a non-ASCII letter'; Value = "caf$([char]0x00E9)" }
    ) {
        $line = InModuleScope $script:ModuleName -Parameters @{ A = @($script:Echo, '--v', $Value, 'END') } {
            param($A)
            ConvertTo-NativeArgumentString -Argument $A
        }
        Format-Argv (Invoke-ArgvEcho -CommandLine $line) | Should -BeExactly (Format-Argv @('--v', $Value, 'END'))
    }

    It 'quotes <Name> exactly' -ForEach @(
        @{ Name = 'a trailing backslash'; Value = 'C:\m\'; Expected = '"C:\m\\"' }
        @{ Name = 'two trailing backslashes'; Value = 'C:\m\\'; Expected = '"C:\m\\\\"' }
        @{ Name = 'a backslash before a quote'; Value = 'a\"b'; Expected = '"a\\\"b"' }
        @{ Name = 'two backslashes before a quote'; Value = 'a\\"b'; Expected = '"a\\\\\"b"' }
        @{ Name = 'a backslash before a quote and at the end'; Value = 'a\"b\'; Expected = '"a\\\"b\\"' }
        @{ Name = 'a quote'; Value = 'x"y'; Expected = '"x\"y"' }
        @{ Name = 'a lone quote'; Value = '"'; Expected = '"\""' }
        @{ Name = 'a lone backslash'; Value = '\'; Expected = '"\\"' }
        @{ Name = 'a value ending in a quote'; Value = 'a"'; Expected = '"a\""' }
        @{ Name = 'an empty value'; Value = ''; Expected = '""' }
        @{ Name = 'a backslash before a final newline'; Value = "a\`n"; Expected = "`"a\`n`"" }
        @{ Name = 'interior backslashes'; Value = 'C:\a\b'; Expected = '"C:\a\b"' }
    ) {
        $quoted = InModuleScope $script:ModuleName -Parameters @{ V = $Value } {
            param($V)
            ConvertTo-NativeArgumentString -Argument @($V)
        }
        $quoted | Should -BeExactly $Expected
    }

    It 'joins several arguments with single spaces' {
        $line = InModuleScope $script:ModuleName { ConvertTo-NativeArgumentString -Argument @('a', 'b c', '') }
        $line | Should -BeExactly '"a" "b c" ""'
    }

    It 'returns an empty string for an empty argument list' {
        $line = InModuleScope $script:ModuleName { ConvertTo-NativeArgumentString -Argument @() }
        $line | Should -BeExactly ''
    }

    It 'quotes a null element as an empty argument' {
        $line = InModuleScope $script:ModuleName { ConvertTo-NativeArgumentString -Argument @($null, 'a') }
        $line | Should -BeExactly '"" "a"'
    }

    It 'refuses an argument that contains a NUL character without echoing it' {
        $thrown = { InModuleScope $script:ModuleName { ConvertTo-NativeArgumentString -Argument @('ok', "se$([char]0)cret") } } |
            Should -Throw -ExpectedMessage 'Native argument 1 contains a NUL character*' -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*cret*'
    }
}

Describe 'Get-PredictiveInsights: native argument passing' {
    BeforeEach {
        foreach ($envName in 'ARC_AI_FORCE_MOCKS', 'ARC_AI_FORCE_PYTHON_FAIL') {
            [Environment]::SetEnvironmentVariable($envName, $null, 'Process')
        }
        $common = @{
            PythonExecutable = $script:Python
            ScriptPath       = $script:Echo
            TimeoutSeconds   = 60
            MaxRetries       = 0
        }
    }

    It 'passes a server name that contains quotes as one argument' {
        $server = 'x" --modeldir "C:\evil'
        $r = Get-PredictiveInsights -ServerName $server -CorrelationId 'cid-g1' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @('--servername', $server, '--analysistype', 'Full', '--correlation-id', 'cid-g1'))
    }

    It 'passes a model directory with a trailing backslash and a config path with spaces exactly' {
        $r = Get-PredictiveInsights -ServerName 'SRV02' -AIModelDirectory 'C:\models\' -AIConfigPath 'C:\cfg dir\ai config.json' `
            -CorrelationId 'cid-g2' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @(
                '--servername', 'SRV02', '--analysistype', 'Full', '--modeldir', 'C:\models\',
                '--configpath', 'C:\cfg dir\ai config.json', '--correlation-id', 'cid-g2'))
    }

    It 'passes plain values in the documented order and the script path as Python''s argv[0]' {
        $r = Get-PredictiveInsights -ServerName 'SRV03' -AnalysisType Health -CorrelationId 'cid-g3' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @('--servername', 'SRV03', '--analysistype', 'Health', '--correlation-id', 'cid-g3'))
        [string]$r.argv0 | Should -BeExactly $script:Echo
        $r.PSServerName | Should -BeExactly 'SRV03'
    }

    It 'passes a correlation ID that contains a quote as one quoted argument' {
        # A quote cannot reach Python here: the correlation ID is also part of the redirect file
        # names, and a quote is not allowed in a Windows file name (a residual). This row checks
        # the string handed to Start-Process instead.
        $env:ARC_AI_FORCE_MOCKS = '1'
        Mock Start-Process -ModuleName $script:ModuleName { throw 'mocked' }
        try { Get-PredictiveInsights -ServerName 'SRV04' -CorrelationId 'c"d' @common | Out-Null } catch { $null = $_ }
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike '* "--correlation-id" "c\"d"'
        }
    }

    It 'refuses a server name that contains a NUL character before starting Python' {
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run' }
        $thrown = { Get-PredictiveInsights -ServerName "se$([char]0)cret" -CorrelationId 'cid-g5' @common } |
            Should -Throw -ExpectedMessage 'Native argument 2 contains a NUL character*' -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*cret*'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a NUL server name under ARC_AI_FORCE_MOCKS too' {
        $env:ARC_AI_FORCE_MOCKS = '1'
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run' }
        $thrown = { Get-PredictiveInsights -ServerName "se$([char]0)cret" -CorrelationId 'cid-g6' @common } |
            Should -Throw -ExpectedMessage 'Native argument 2 contains a NUL character*' -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*cret*'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Get-PredictiveInsights: batch-file Python executables' {
    # cmd.exe does not parse the C runtime's quoting, so a .bat or .cmd "python" would let a
    # crafted argument run a command. Each shim writes a marker when it runs at all.
    BeforeAll {
        $script:BinDir = Join-Path $TestDrive 'bin'
        New-Item -ItemType Directory -Path $script:BinDir -Force | Out-Null
        $script:Marker = Join-Path $script:BinDir 'ran.txt'
        foreach ($shim in 'python.bat', 'python.CMD', 'pr51py.bat') {
            Set-Content -Path (Join-Path $script:BinDir $shim) -Encoding ascii -Value "@echo ran> `"$script:Marker`""
        }
        $script:FallbackDir = Join-Path $TestDrive 'fallback'
        New-Item -ItemType Directory -Path $script:FallbackDir -Force | Out-Null
        Set-Content -Path (Join-Path $script:FallbackDir 'python3.bat') -Encoding ascii -Value "@echo ran> `"$script:Marker`""
    }

    BeforeEach {
        foreach ($envName in 'ARC_AI_FORCE_MOCKS', 'ARC_AI_FORCE_PYTHON_FAIL') {
            [Environment]::SetEnvironmentVariable($envName, $null, 'Process')
        }
        [Environment]::SetEnvironmentVariable('PATH', $script:SavedEnv['PATH'], 'Process')
        Remove-Item -LiteralPath $script:Marker -ErrorAction SilentlyContinue
        Mock Start-Process -ModuleName $script:ModuleName { throw 'Start-Process must not run' }
    }

    AfterEach {
        [Environment]::SetEnvironmentVariable('PATH', $script:SavedEnv['PATH'], 'Process')
    }

    It 'refuses a <Shim> Python executable before starting anything' -ForEach @(
        @{ Shim = 'python.bat' }
        @{ Shim = 'python.CMD' }
    ) {
        $exe = Join-Path $script:BinDir $Shim
        { Get-PredictiveInsights -ServerName 'SRV05' -PythonExecutable $exe -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage "Python executable '*$(Split-Path -Leaf $exe)' is a batch file*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a bare name that PATH resolves to a batch file' {
        $env:PATH = "$script:BinDir;$env:PATH"
        $exe = Join-Path $script:BinDir 'pr51py.bat'
        { Get-PredictiveInsights -ServerName 'SRV06' -PythonExecutable 'pr51py' -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage "Python executable '*$(Split-Path -Leaf $exe)' is a batch file*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a python3 fallback that is a batch file' {
        # No python on PATH, so the default 'python' falls back to python3, here a batch file.
        $env:PATH = $script:FallbackDir
        $exe = Join-Path $script:FallbackDir 'python3.bat'
        { Get-PredictiveInsights -ServerName 'SRV07' -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage "Python executable '*$(Split-Path -Leaf $exe)' is a batch file*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a batch file named <Name>' -ForEach @(
        # Windows drops trailing dots and spaces from a file name, so these start python.bat.
        @{ Name = 'with a trailing dot'; Given = 'python.bat.'; Shown = 'python.bat.' }
        @{ Name = 'with a trailing space'; Given = 'python.bat '; Shown = 'python.bat ' }
        @{ Name = 'without its extension'; Given = 'python'; Shown = 'python.bat' }
    ) {
        $exe = Join-Path $script:BinDir $Given
        { Get-PredictiveInsights -ServerName 'SRV09' -PythonExecutable $exe -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage "Python executable '*$Shown' is a batch file*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a quoted Python executable path, even under ARC_AI_FORCE_MOCKS' {
        # Under the forced-mock hook the version probe is skipped, so only this refusal stops a
        # quoted batch path from reaching Start-Process (probed: the .bat then ran).
        $env:ARC_AI_FORCE_MOCKS = '1'
        $exe = '"' + (Join-Path $script:BinDir 'python.bat') + '"'
        { Get-PredictiveInsights -ServerName 'SRV11' -PythonExecutable $exe -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage "Python executable '*' contains a double quote*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'still reports an empty Python executable as not found' {
        { Get-PredictiveInsights -ServerName 'SRV10' -PythonExecutable '' -ScriptPath $script:Echo } |
            Should -Throw -ExpectedMessage 'Python executable not found.'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'launches the full path that a bare python name resolves to' {
        $env:PATH = "$(Split-Path -Parent $script:Python);$env:PATH"
        Mock Start-Process -ModuleName $script:ModuleName { throw 'mocked' }
        $env:ARC_AI_FORCE_MOCKS = '1'
        $bare = [System.IO.Path]::GetFileNameWithoutExtension($script:Python)
        $r = Get-PredictiveInsights -ServerName 'SRV08' -PythonExecutable $bare -ScriptPath $script:Echo -CorrelationId 'cid-b5'
        $r.PSServerName | Should -BeExactly 'SRV08'
        Should -Invoke Start-Process -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $script:Python -and $ArgumentList.Count -eq 1 -and $ArgumentList[0] -clike '* "--servername" "SRV08" *'
        }
    }
}

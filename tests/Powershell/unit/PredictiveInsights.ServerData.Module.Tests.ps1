# Get-PredictiveInsights -ServerData (AR-18, PR-53). Telemetry given as a hashtable reaches the
# engine as one --serverdatajson argument. The engine's schema requires server_name_id and has
# scalar fields only, so the function fills server_name_id from -ServerName, refuses one that
# names another server, sends flat scalar values only, and refuses everything else before
# the engine starts. An argv echo stands in for invoke_ai_engine.py and parses the payload the way
# the engine does (json.loads); the last Describe runs the real engine and needs the packages
# in requirements.txt, so it carries the PythonEngine tag.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
    Import-Module (Join-Path $script:RepoRoot 'src\Powershell\AzureArcFramework.psd1') -Force

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'ServerData tests need python.exe on PATH (outside WindowsApps).' }

    # The echo stands in for invoke_ai_engine.py: it returns its argv and, when --serverdatajson
    # is present, the payload as json.loads reads it. json.dumps escapes non-ASCII, so the
    # redirect file's code page cannot alter a value.
    $script:EchoDir = Join-Path $TestDrive 'dir with space'
    New-Item -ItemType Directory -Path $script:EchoDir -Force | Out-Null
    $script:Echo = Join-Path $script:EchoDir 'invoke_ai_engine.py'
    Set-Content -Path $script:Echo -Encoding ascii -Value @(
        'import json, sys'
        'args = sys.argv[1:]'
        'out = {"argv": args, "hasdata": "--serverdatajson" in args}'
        'if out["hasdata"]:'
        '    out["serverdata"] = json.loads(args[args.index("--serverdatajson") + 1])'
        'sys.stdout.write(json.dumps(out))'
    )

    # One JSON string per argv list, so `Format-Argv $got | Should -BeExactly (Format-Argv $want)`
    # compares the count and every element exactly, and a failure shows both lists.
    function Format-Argv {
        param($Argv)
        ConvertTo-Json -Compress -InputObject @(@($Argv) | ForEach-Object { [string]$_ })
    }

    function Get-ExpectedArgv {
        param([string]$Json, [string]$Cid)
        @('--servername', 'SRV01', '--analysistype', 'Full', '--serverdatajson', $Json, '--correlation-id', $Cid)
    }
}

Describe 'Get-PredictiveInsights -ServerData: the argument Python receives' {
    BeforeEach {
        $common = @{
            ServerName       = 'SRV01'
            PythonExecutable = $script:Python
            ScriptPath       = $script:Echo
            TimeoutSeconds   = 60
            MaxRetries       = 0
        }
    }

    It 'sends ServerData as one --serverdatajson argument before --correlation-id' {
        $r = Get-PredictiveInsights -ServerData @{ cpu_usage = 0.75 } -CorrelationId 'cid-s1' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv '{"server_name_id":"SRV01","cpu_usage":0.75}' 'cid-s1'))
        $r.serverdata.cpu_usage | Should -Be 0.75
        $r.serverdata.server_name_id | Should -BeExactly 'SRV01'
    }

    It 'sends --serverdatajson after --modeldir and --configpath' {
        # A model directory that exists is checked first and could be refused (PR-66); a missing one is
        # passed as its full path, the same string here. This row needs C:\m to be absent.
        Test-Path -LiteralPath 'C:\m' | Should -BeFalse
        $r = Get-PredictiveInsights -ServerData @{ cpu_usage = 0.75 } -AIModelDirectory 'C:\m' -AIConfigPath 'C:\c.json' `
            -CorrelationId 'cid-s1b' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @(
                '--servername', 'SRV01', '--analysistype', 'Full', '--modeldir', 'C:\m', '--configpath', 'C:\c.json',
                '--serverdatajson', '{"server_name_id":"SRV01","cpu_usage":0.75}', '--correlation-id', 'cid-s1b'))
    }

    It 'keeps the positions of the parameters declared before ServerData' {
        $r = Get-PredictiveInsights 'SRV01' 'Health' $script:Python $script:Echo '' '' 60 0 'cid-pos'
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @('--servername', 'SRV01', '--analysistype', 'Health', '--correlation-id', 'cid-pos'))
    }

    It 'sends a key that differs from server_name_id by a zero-width space as its own key' {
        # Ordinal comparison: PowerShell's culture-aware -ieq treats the zero-width space as absent.
        $lookalike = 'server_name_id' + [char]0x200B
        $r = Get-PredictiveInsights -ServerData @{ $lookalike = 'x53' } -CorrelationId 'cid-zw' @common
        @($r.serverdata.PSObject.Properties).Count | Should -Be 2
        $r.serverdata.server_name_id | Should -BeExactly 'SRV01'
        # -ceq also compares by culture and would match server_name_id too, so compare ordinally.
        @($r.serverdata.PSObject.Properties |
                Where-Object { [string]::Equals($_.Name, $lookalike, [System.StringComparison]::Ordinal) } |
                ForEach-Object { $_.Value }) -join ',' | Should -BeExactly 'x53'
    }

    It 'sends a key named Keys like any other key' {
        # A key named Keys hides the Hashtable's Keys property, so the payload is read through
        # the enumerator.
        $r = Get-PredictiveInsights -ServerData @{ Keys = 1; cpu_usage = 0.75 } -CorrelationId 'cid-s12' @common
        @($r.serverdata.PSObject.Properties.Name | Sort-Object) -join ',' | Should -BeExactly 'cpu_usage,Keys,server_name_id'
        $r.serverdata.Keys | Should -Be 1
        $r.serverdata.cpu_usage | Should -Be 0.75
    }

    It 'omits --serverdatajson when ServerData is $null' {
        $r = Get-PredictiveInsights -ServerData $null -CorrelationId 'cid-s2' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv @('--servername', 'SRV01', '--analysistype', 'Full', '--correlation-id', 'cid-s2'))
        $r.hasdata | Should -BeFalse
    }

    It 'sends an empty ServerData as the server name alone' {
        $r = Get-PredictiveInsights -ServerData @{} -CorrelationId 'cid-s3' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv '{"server_name_id":"SRV01"}' 'cid-s3'))
    }

    It 'fills server_name_id from -ServerName and keeps every given key' {
        $r = Get-PredictiveInsights -ServerData ([ordered]@{ cpu_usage = 0.75; memory_usage = 0.6; error_count = 2 }) `
            -CorrelationId 'cid-s4' @common
        @($r.serverdata.PSObject.Properties.Name | Sort-Object) -join ',' |
            Should -BeExactly 'cpu_usage,error_count,memory_usage,server_name_id'
        $r.serverdata.server_name_id | Should -BeExactly 'SRV01'
        $r.serverdata.cpu_usage | Should -Be 0.75
        $r.serverdata.memory_usage | Should -Be 0.6
        $r.serverdata.error_count | Should -Be 2
    }

    It 'accepts a server_name_id that equals -ServerName in another casing and sends -ServerName' {
        $r = Get-PredictiveInsights -ServerData @{ server_name_id = 'srv01' } -CorrelationId 'cid-s5' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv '{"server_name_id":"SRV01"}' 'cid-s5'))
    }

    It 'sends a mis-cased Server_Name_Id key as server_name_id' {
        $r = Get-PredictiveInsights -ServerData @{ Server_Name_Id = 'SRV01' } -CorrelationId 'cid-s6' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv '{"server_name_id":"SRV01"}' 'cid-s6'))
    }

    It 'sends <CaseName> unchanged' -ForEach @(
        @{ CaseName = 'an int'; CaseValue = 5; CaseJson = '{"server_name_id":"SRV01","v":5}' }
        @{ CaseName = 'a long beyond 2^53'; CaseValue = [long]9007199254740993; CaseJson = '{"server_name_id":"SRV01","v":9007199254740993}' }
        @{ CaseName = 'a double'; CaseValue = 0.1; CaseJson = '{"server_name_id":"SRV01","v":0.1}' }
        @{ CaseName = 'a decimal'; CaseValue = [decimal]0.75; CaseJson = '{"server_name_id":"SRV01","v":0.75}' }
        @{ CaseName = 'a byte'; CaseValue = [byte]200; CaseJson = '{"server_name_id":"SRV01","v":200}' }
        @{ CaseName = 'false'; CaseValue = $false; CaseJson = '{"server_name_id":"SRV01","v":false}' }
        @{ CaseName = 'true'; CaseValue = $true; CaseJson = '{"server_name_id":"SRV01","v":true}' }
        @{ CaseName = 'a null value'; CaseValue = $null; CaseJson = '{"server_name_id":"SRV01","v":null}' }
        @{ CaseName = 'the string NaN'; CaseValue = 'NaN'; CaseJson = '{"server_name_id":"SRV01","v":"NaN"}' }
        @{ CaseName = 'a string with quotes, an injected option and a trailing backslash'; CaseValue = 'x" --modeldir "C:\evil\'; CaseJson = '{"server_name_id":"SRV01","v":"x\" --modeldir \"C:\\evil\\"}' }
        @{ CaseName = 'a non-ASCII string'; CaseValue = "caf$([char]0x00E9)"; CaseJson = "{`"server_name_id`":`"SRV01`",`"v`":`"caf$([char]0x00E9)`"}" }
        @{ CaseName = 'a string with a NUL character'; CaseValue = "a$([char]0)b"; CaseJson = '{"server_name_id":"SRV01","v":"a\u0000b"}' }
        @{ CaseName = 'an sbyte'; CaseValue = [sbyte]-5; CaseJson = '{"server_name_id":"SRV01","v":-5}' }
        @{ CaseName = 'an int16'; CaseValue = [int16]-300; CaseJson = '{"server_name_id":"SRV01","v":-300}' }
        @{ CaseName = 'a uint16'; CaseValue = [uint16]60000; CaseJson = '{"server_name_id":"SRV01","v":60000}' }
        @{ CaseName = 'a uint32'; CaseValue = [uint32]4000000000; CaseJson = '{"server_name_id":"SRV01","v":4000000000}' }
        @{ CaseName = 'a uint64'; CaseValue = [uint64]::MaxValue; CaseJson = '{"server_name_id":"SRV01","v":18446744073709551615}' }
        @{ CaseName = 'a finite single'; CaseValue = [single]0.75; CaseJson = '{"server_name_id":"SRV01","v":0.75}' }
        @{ CaseName = 'an empty string'; CaseValue = ''; CaseJson = '{"server_name_id":"SRV01","v":""}' }
    ) {
        $r = Get-PredictiveInsights -ServerData @{ v = $CaseValue } -CorrelationId 'cid-s7' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv $CaseJson 'cid-s7'))
        # Compared as JSON text, so a NUL character never reaches a failure message.
        ConvertTo-Json -Compress -InputObject $r.serverdata.v | Should -BeExactly (ConvertTo-Json -Compress -InputObject $CaseValue)
    }

    It 'sends <CaseName> as its plain value, without its note properties' -ForEach @(
        @{ CaseName = 'an int carrying a note property'; CaseBase = 53001; CaseJson = '{"server_name_id":"SRV01","v":53001}' }
        @{ CaseName = 'a double carrying a note property'; CaseBase = 0.53; CaseJson = '{"server_name_id":"SRV01","v":0.53}' }
    ) {
        # The wrapper is built here, not in the -ForEach data: `5 | Add-Member` attaches the note
        # to PowerShell's shared boxed 5, so a value built in the data may or may not arrive wrapped.
        $wrapped = [psobject]::AsPSObject($CaseBase)
        Add-Member -InputObject $wrapped -NotePropertyName LeakNote -NotePropertyValue 'leak-MRK' -Force
        # Premise: ConvertTo-Json would send the note, so this row sees a dropped unwrap.
        ConvertTo-Json -Compress -InputObject @{ v = $wrapped } | Should -BeLike '*leak-MRK*'
        $r = Get-PredictiveInsights -ServerData @{ v = $wrapped } -CorrelationId 'cid-s13' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv $CaseJson 'cid-s13'))
    }

    It 'sends <CaseName> as an ISO 8601 string' -ForEach @(
        @{ CaseName = 'a UTC [datetime]'; CaseValue = [datetime]::new(2024, 1, 15, 10, 30, 0, [System.DateTimeKind]::Utc); CaseText = '2024-01-15T10:30:00.0000000Z' }
        @{ CaseName = 'an Unspecified-kind [datetime], without an offset'; CaseValue = [datetime]::new(2024, 1, 15, 10, 30, 0, [System.DateTimeKind]::Unspecified); CaseText = '2024-01-15T10:30:00.0000000' }
        @{ CaseName = 'a [datetimeoffset]'; CaseValue = [datetimeoffset]::new(2024, 1, 15, 10, 30, 0, [timespan]::FromHours(2)); CaseText = '2024-01-15T10:30:00.0000000+02:00' }
    ) {
        $r = Get-PredictiveInsights -ServerData @{ timestamp = $CaseValue } -CorrelationId 'cid-s8' @common
        $r.argv[5] | Should -BeExactly ('{"server_name_id":"SRV01","timestamp":"' + $CaseText + '"}')
    }

    It 'accepts ServerData that serializes to exactly 8192 characters' {
        # '{"server_name_id":"SRV01","p":""}' is 33 characters.
        $r = Get-PredictiveInsights -ServerData @{ p = 'x' * (8192 - 33) } -CorrelationId 'cid-s9' @common
        $r.argv[5].Length | Should -Be 8192
        $r.serverdata.p.Length | Should -Be (8192 - 33)
    }

    It 'passes 8192 characters of quote-heavy ServerData through the command line exactly' {
        # Each quote is \" in JSON and \\\" on the command line, so this payload roughly doubles
        # there; one x plus 4079 quotes makes the JSON exactly 8192 characters.
        $value = 'x' + ('"' * 4079)
        $json = '{"server_name_id":"SRV01","p":"x' + ('\"' * 4079) + '"}'
        $json.Length | Should -Be 8192
        $r = Get-PredictiveInsights -ServerData @{ p = $value } -CorrelationId 'cid-s9b' @common
        Format-Argv $r.argv | Should -BeExactly (Format-Argv (Get-ExpectedArgv $json 'cid-s9b'))
        $r.serverdata.p | Should -BeExactly $value
    }

    It 'leaves the caller''s hashtable unchanged' {
        $stamp = [datetime]::new(2024, 1, 15, 0, 0, 0, [System.DateTimeKind]::Utc)
        $given = @{ Server_Name_Id = 'srv01'; t = $stamp }
        $null = Get-PredictiveInsights -ServerData $given -CorrelationId 'cid-s10' @common
        $given.Count | Should -Be 2
        @($given.Keys | ForEach-Object { [string]$_ } | Sort-Object) -join ',' | Should -BeExactly 'Server_Name_Id,t'
        $given['Server_Name_Id'] | Should -BeExactly 'srv01'
        $given['t'] | Should -BeOfType [datetime]
        $given['t'] | Should -Be $stamp
    }

    It 'adds no server_name_id key to the caller''s hashtable' {
        $given = @{ cpu_usage = 0.75 }
        $null = Get-PredictiveInsights -ServerData $given -CorrelationId 'cid-s10b' @common
        $given.Count | Should -Be 1
        @($given.Keys) -join ',' | Should -BeExactly 'cpu_usage'
    }

    It 'writes the server data''s length, not its content, to the Verbose stream' {
        $json = '{"server_name_id":"SRV01","marker":"MRK-53-verbose"}'
        $output = Get-PredictiveInsights -ServerData @{ marker = 'MRK-53-verbose' } -CorrelationId 'cid-s11' -Verbose @common 4>&1
        $verbose = @($output | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
        $executing = @($verbose | Where-Object { $_ -like 'Executing:*' })
        $executing.Count | Should -Be 1
        $executing[0] | Should -BeLike ('*"--serverdatajson" "<' + $json.Length + ' characters>" "--correlation-id" "cid-s11"*')
        @($verbose | Where-Object { $_ -like '*MRK-53-verbose*' }).Count | Should -Be 0
        # The call itself still sent the payload.
        $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.VerboseRecord] })
        $result[-1].serverdata.marker | Should -BeExactly 'MRK-53-verbose'
    }
}

Describe 'Get-PredictiveInsights -ServerData: refused before the engine starts' {
    BeforeEach {
        $common = @{
            ServerName       = 'SRV01'
            PythonExecutable = $script:Python
            ScriptPath       = $script:Echo
            TimeoutSeconds   = 60
            MaxRetries       = 0
            CorrelationId    = 'cid-f'
        }
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName { throw 'Start-PredictiveInsightsProcess must not run' }
    }

    It 'refuses a server_name_id that is <CaseName>' -ForEach @(
        @{ CaseName = 'another server'; CaseValue = 'OTHER-MRK' }
        @{ CaseName = '$null'; CaseValue = $null }
        @{ CaseName = 'empty'; CaseValue = '' }
    ) {
        $thrown = { Get-PredictiveInsights -ServerData @{ server_name_id = $CaseValue } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'server_name_id' does not match -ServerName*" -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*OTHER-MRK*'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a server_name_id that differs from -ServerName by a zero-width space' {
        $thrown = { Get-PredictiveInsights -ServerData @{ server_name_id = 'SRV01' + [char]0x200B } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'server_name_id' does not match -ServerName*" -PassThru
        $thrown.Exception.Message.Contains([string][char]0x200B) | Should -BeFalse
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a server_name_id that names another server beside a key named Keys' {
        $thrown = { Get-PredictiveInsights -ServerData @{ Keys = 'x'; server_name_id = 'OTHER-MRK' } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'server_name_id' does not match -ServerName*" -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*OTHER-MRK*'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a mis-cased Server_Name_Id key that names another server' {
        $thrown = { Get-PredictiveInsights -ServerData @{ Server_Name_Id = 'OTHER-MRK' } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'Server_Name_Id' does not match -ServerName*" -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*OTHER-MRK*'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses <CaseName>' -ForEach @(
        @{ CaseName = 'a nested hashtable'; CaseValue = @{ a = 'MRK-n' }; CaseType = 'System.Collections.Hashtable' }
        @{ CaseName = 'an array'; CaseValue = @('MRK-a', 2); CaseType = 'System.Object[]' }
        @{ CaseName = 'a PSCustomObject'; CaseValue = [pscustomobject]@{ a = 'MRK-o' }; CaseType = 'System.Management.Automation.PSCustomObject' }
        @{ CaseName = 'a char'; CaseValue = [char]'M'; CaseType = 'System.Char' }
        @{ CaseName = 'a guid'; CaseValue = [guid]'00000000-0000-0000-0000-00000000053a'; CaseType = 'System.Guid' }
        @{ CaseName = 'an enum'; CaseValue = [System.DayOfWeek]::Monday; CaseType = 'System.DayOfWeek' }
    ) {
        $thrown = { Get-PredictiveInsights -ServerData @{ v = $CaseValue } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'v' holds a $([WildcardPattern]::Escape($CaseType));*" -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*MRK-*'
        $thrown.Exception.Message | Should -Not -BeLike '*53a*'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses <CaseName>' -ForEach @(
        @{ CaseName = 'NaN'; CaseValue = [double]::NaN }
        @{ CaseName = 'positive infinity'; CaseValue = [double]::PositiveInfinity }
        @{ CaseName = 'a single negative infinity'; CaseValue = [single]::NegativeInfinity }
    ) {
        { Get-PredictiveInsights -ServerData @{ v = $CaseValue } @common } |
            Should -Throw -ExpectedMessage "ServerData key 'v' is NaN or infinite*"
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a key that is not a string' {
        { Get-PredictiveInsights -ServerData @{ 1 = 0.5 } @common } |
            Should -Throw -ExpectedMessage "ServerData has a key of type 'System.Int32'; every key must be a string*"
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses ServerData that serializes to 8193 characters' {
        $thrown = { Get-PredictiveInsights -ServerData @{ p = 'x' * (8193 - 33) } @common } |
            Should -Throw -ExpectedMessage 'ServerData serializes to 8193 characters; the limit is 8192*' -PassThru
        $thrown.Exception.Message | Should -Not -BeLike '*xxxx*'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Get-PredictiveInsights -ServerData: the real engine' -Tag 'PythonEngine' {
    # Needs the packages in requirements.txt (CI's Pester job installs them). The record and
    # proof workflows install none, so they exclude this tag.
    BeforeAll {
        # The model directory sits in a folder only the current user, SYSTEM and Administrators can write,
        # so that it passes the PR-66 check on hosts whose TEMP grants Users write access (CI's sandbox).
        . (Join-Path $script:RepoRoot 'tests\Powershell\_support\New-TrustedModelDirectory.ps1')
        $script:Models = New-TrustedModelDirectory -Container (Join-Path $TestDrive 'trusted')
        $script:AIConfig = Join-Path $script:RepoRoot 'src\config\ai_config.json'
        $setup = Join-Path $script:RepoRoot 'tests\Python\helpers\setup_dummy_models_for_ps_integration.py'
        $setupLog = Join-Path $TestDrive 'setup-models.log'
        & $script:Python $setup $script:Models $script:AIConfig *> $setupLog
        if ($LASTEXITCODE -ne 0) { throw "Building the dummy models failed with exit code $LASTEXITCODE; see $setupLog." }
        # Premise (PR-66): the model directory under TestDrive passes the ACL check on this host. The
        # reason names the path and the principal when it does not.
        $trust = InModuleScope $script:ModuleName -Parameters @{ Dir = $script:Models } { param($Dir) Test-ModelDirectoryTrust -Path $Dir }
        if ($trust.Status -cne 'Trusted') { throw "PR-66 premise: the TestDrive model directory is $($trust.Status): $($trust.Reason)" }
    }

    It 'returns insights from the real engine for ServerData without server_name_id' {
        $r = Get-PredictiveInsights -ServerName 'SRV01' -ServerData @{ cpu_usage = 0.75; memory_usage = 0.6 } `
            -PythonExecutable $script:Python -AIModelDirectory $script:Models -AIConfigPath $script:AIConfig `
            -TimeoutSeconds 120 -MaxRetries 0 -CorrelationId 'cid-e1'
        $r.input_servername | Should -BeExactly 'SRV01'
        $r.correlation_id | Should -BeExactly 'cid-e1'
        $r.PSServerName | Should -BeExactly 'SRV01'
        [double]$r.overall_risk.score | Should -BeGreaterOrEqual 0
        [double]$r.overall_risk.score | Should -BeLessOrEqual 1
        $r.overall_risk.level | Should -BeOfType [string]
    }
}

# tests/Powershell/unit/RemediationExecutor.Tests.ps1
# Remediation executor policy (PR-49): Script and Function actions are refused; an Executable runs only
# when its RemediationActionId is in actions\allowlist.json, and then only the listed System32 file with the
# listed arguments; a requested backup fails closed; validation ScriptExecutionCheck and FunctionCall steps
# are refused. remediation\ is never loaded by the module, so these rows dot-source the files.
# -ForEach data holds content strings only: $TestDrive is $null at Discovery.

Describe 'Remediation executor policy' {

BeforeAll {
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\Powershell'))
    . (Join-Path $script:SrcRoot 'remediation\Start-RemediationAction.ps1')
    . (Join-Path $script:SrcRoot 'remediation\Test-RemediationResult.ps1')
    $script:SysDir = [System.Environment]::SystemDirectory
    $script:Who = Join-Path $script:SysDir 'whoami.exe'
    $script:WhoAllow = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":["/user"]}}}'

    function New-TestAction {
        param([object]$Id = 'REM_T', [object]$Type = 'Executable', [string]$Target = 'whoami.exe', [hashtable]$Params = @{}, [string]$Function = '')
        [PSCustomObject]@{
            RemediationActionId = $Id; Title = 'Test action'; Description = 'test'; ImplementationType = $Type
            TargetScriptPath = $Target; TargetFunction = $Function; ResolvedParameters = $Params
        }
    }
    function New-TestFile {
        param([string]$Name, [string]$Content)
        $path = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllText($path, $Content)
        $path
    }
    function Get-ResultNames { param($Result) @($Result.PSObject.Properties.Name | Sort-Object) }
    # A backup stub whose Backup-OperationState counts its calls and returns whatever $global:Pr49BackupReturn emits.
    $script:StubBackup = 'function Backup-OperationState { [CmdletBinding()] param($OperationId, $BackupPathBase, $ItemsToBackup, $LogPath, [switch]$Compress, [switch]$KeepUncompressed) $global:Pr49BackupCalls++; & $global:Pr49BackupReturn }'
}

BeforeEach {
    $global:Pr49BackupCalls = 0
    $global:Pr49BackupReturn = { [PSCustomObject]@{ Status = 'Success' } }
    $global:Pr49Sentinel = Join-Path $TestDrive ("sentinel-" + [guid]::NewGuid().ToString('N'))
    $script:Log = Join-Path $TestDrive 'rem.log'
}

AfterAll {
    Remove-Variable -Name Pr49BackupCalls, Pr49BackupReturn, Pr49Sentinel -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -Path Function:global:Invoke-Pr49Sentinel, Function:global:Backup-OperationState -ErrorAction SilentlyContinue
}

Describe 'Start-RemediationAction: refused implementation types' {
    BeforeAll {
        function global:Invoke-Pr49Sentinel { [System.IO.File]::WriteAllText($global:Pr49Sentinel, 'x') }
    }

    It 'refuses a Function action without looking the function up' {
        Mock Get-Command { throw 'Get-Command must not run' }
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Function' -Function 'Invoke-Pr49Sentinel' -Target '') -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'FunctionDisabled'
        $result.BackupSuccessful | Should -BeFalse
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
        Should -Invoke Get-Command -Times 0 -Exactly
    }

    It 'refuses a Script action and does not run the script (<Name>)' -ForEach @(
        @{ Name = 'plain path'; Leaf = 'evil.ps1'; Target = 'evil.ps1' }
        @{ Name = 'wildcard path'; Leaf = 'wild-target.ps1'; Target = 'wild-t*.ps1' }
    ) {
        New-TestFile -Name $Leaf -Content "[System.IO.File]::WriteAllText('$global:Pr49Sentinel', 'x')" | Out-Null
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Script' -Target (Join-Path $TestDrive $Target)) -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'ScriptDisabled'
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
    }

    # Label, not Spelling, names the row: a test name ending in a space does not round-trip through the proof tooling.
    It 'never executes a type spelled <Label>' -ForEach @(
        @{ Label = 'script'; Spelling = 'script' }
        @{ Label = 'FUNCTION'; Spelling = 'FUNCTION' }
        @{ Label = 'Executable with a trailing space'; Spelling = 'Executable ' }
        @{ Label = 'executable'; Spelling = 'executable' }
        @{ Label = 'Bogus'; Spelling = 'Bogus' }
    ) {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
        $allow = New-TestFile -Name 'allow.json' -Content $script:WhoAllow
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type $Spelling) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        $result.Errors | Should -Match 'Unsupported ImplementationType'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses an ImplementationType that is not a single string' {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
        $allow = New-TestFile -Name 'allow.json' -Content $script:WhoAllow
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type @('Manual', 'Executable')) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'ImplementationTypeInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'still runs a Manual action with no refusal' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Manual' -Target '') -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'ManualActionRequired'
        $result.PolicyRefusal | Should -BeNullOrEmpty
    }

    It 'returns a refusal with the same properties as a success' {
        $manual = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Manual' -Target '') -LogPath $script:Log -Confirm:$false
        $refused = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Script' -Target 'x.ps1') -LogPath $script:Log -Confirm:$false
        Get-ResultNames $refused | Should -Be (Get-ResultNames $manual)
        (Get-ResultNames $manual) -ccontains 'PolicyRefusal' | Should -BeTrue
    }
}

Describe 'Start-RemediationAction: allowlisted executables' {
    BeforeEach {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
        $script:Allow = New-TestFile -Name 'allow.json' -Content $script:WhoAllow
    }

    It 'launches exactly the System32 file with the pinned arguments' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $script:Who -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -ceq '/user'
        }
    }

    It 'never passes the rule parameters as arguments' {
        Start-RemediationAction -ApprovedAction (New-TestAction -Params @{ Args = 'x y'; Other = '/z' }) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false | Out-Null
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $script:Who -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -ceq '/user'
        }
    }

    It 'passes no ArgumentList when the entry has no arguments' {
        $allow = New-TestFile -Name 'allow-noargs.json' -Content '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}'
        Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false | Out-Null
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -ceq $script:Who -and -not $PesterBoundParameters.ContainsKey('ArgumentList') }
    }

    It 'anchors the path on the system directory, not on $env:SystemRoot' {
        $saved = $env:SystemRoot
        try {
            $env:SystemRoot = $TestDrive
            $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        } finally {
            $env:SystemRoot = $saved
        }
        $result.Status | Should -BeExactly 'Success'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -ceq $script:Who }
    }

    It 'refuses an allowlisted file that does not exist' {
        $allow = New-TestFile -Name 'allow-missing.json' -Content '{"schemaVersion":1,"executables":{"REM_T":{"file":"nosuch-pr49.exe","arguments":[]}}}'
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Target 'nosuch-pr49.exe') -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'ExecutableMissing'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses action id <Id> when the allowlist names REM_T' -ForEach @(
        @{ Id = 'REM_U' }, @{ Id = 'rem_t' }, @{ Id = '*' }, @{ Id = 'REM_*' }, @{ Id = 'REM_?' }, @{ Id = 'REM_T ' }, @{ Id = '' }
    ) {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Id $Id) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'ExecutableNotAllowlisted'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses an unlisted id under strict mode without throwing' {
        Set-StrictMode -Version Latest
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Id 'REM_U') -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'ExecutableNotAllowlisted'
        $missingFile = New-TestFile -Name 'allow-nofile.json' -Content '{"schemaVersion":1,"executables":{"REM_T":{"arguments":[]}}}'
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $missingFile -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'accepts the rule target spelled <Spelling>' -ForEach @(
        @{ Spelling = 'WHOAMI.EXE'; Full = $false }, @{ Spelling = 'whoami.exe'; Full = $true }
    ) {
        $target = if ($Full) { $script:Who.ToUpperInvariant() } else { $Spelling }
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Target $target) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $script:Who -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -ceq '/user'
        }
    }

    It 'refuses the rule target <Label>' -ForEach @(
        @{ Label = 'with a trailing dot'; Target = 'whoami.exe.' }
        @{ Label = 'with a trailing space'; Target = 'whoami.exe ' }
        @{ Label = 'in quotes'; Target = '"whoami.exe"' }
        @{ Label = 'with a wildcard'; Target = 'whoam?.exe' }
        @{ Label = 'without the extension'; Target = 'whoami' }
        @{ Label = 'in another folder'; Target = 'C:\x\whoami.exe' }
        @{ Label = 'with forward slashes'; Target = 'SYS/whoami.exe' }
        @{ Label = 'with a traversal'; Target = 'SYS\..\System32\whoami.exe' }
        @{ Label = 'with an environment variable'; Target = '%SystemRoot%\System32\whoami.exe' }
        @{ Label = 'as a device path'; Target = '\\?\SYS\whoami.exe' }
        @{ Label = 'as a UNC path'; Target = '\\localhost\C$\Windows\System32\whoami.exe' }
        @{ Label = 'empty'; Target = '' }
    ) {
        $text = $Target.Replace('SYS/', ($script:SysDir -replace '\\', '/') + '/').Replace('SYS', $script:SysDir)
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Target $text) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'ExecutableTargetMismatch'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'reports a non-zero exit as a failure, not a refusal' {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 5 } }
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.ExitCode | Should -Be 5
        $result.Errors | Should -Match 'code: 5'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        Should -Invoke Start-Process -Times 1 -Exactly
    }

    It 'reports a launch that <Label> as a failure, not a refusal, and does not throw' -ForEach @(
        @{ Label = 'throws'; Throws = $true }, @{ Label = 'returns nothing'; Throws = $false }
    ) {
        if ($Throws) { Mock Start-Process { throw 'launch boom' } } else { Mock Start-Process { } }
        # -ErrorAction Stop turns any error that escapes the function into a failure of this It.
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false -ErrorAction Stop
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        Should -Invoke Start-Process -Times 1 -Exactly
    }

    It 'keeps the rule target out of the refusal message and the log' {
        $esc = [char]27
        $target = "C:\x\who${esc}[33mami.exe"
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Target $target) -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false -ErrorAction Stop
        $result.Errors | Should -BeExactly 'Refused by remediation policy: ExecutableTargetMismatch.'
        [System.IO.File]::ReadAllText($script:Log).Contains($esc) | Should -BeFalse
    }
}

Describe 'Start-RemediationAction: the allowlist file' {
    BeforeEach {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
    }

    It 'refuses every executable when the allowlist is <Label>' -ForEach @(
        @{ Label = 'empty'; Json = '' }
        @{ Label = 'blank'; Json = '   ' }
        @{ Label = 'not JSON'; Json = '{' }
        @{ Label = 'a number'; Json = '1' }
        @{ Label = 'null'; Json = 'null' }
        @{ Label = 'an array'; Json = '[]' }
        @{ Label = 'missing executables'; Json = '{"schemaVersion":1}' }
        @{ Label = 'carrying an extra top-level key'; Json = '{"schemaVersion":1,"executables":{},"extra":1}' }
        @{ Label = 'mis-casing schemaVersion'; Json = '{"SchemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'schemaVersion 2'; Json = '{"schemaVersion":2,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'schemaVersion "1"'; Json = '{"schemaVersion":"1","executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'schemaVersion 1.0'; Json = '{"schemaVersion":1.0,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'schemaVersion true'; Json = '{"schemaVersion":true,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'executables as an array'; Json = '{"schemaVersion":1,"executables":[]}' }
        @{ Label = 'an entry with an extra key'; Json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[],"path":"x"}}}' }
        @{ Label = 'an entry that is a string'; Json = '{"schemaVersion":1,"executables":{"REM_T":"whoami.exe"}}' }
        @{ Label = 'arguments as a string'; Json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":"/user"}}}' }
        @{ Label = 'a duplicate top-level key'; Json = '{"schemaVersion":1,"executables":{},"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'a duplicate entry key'; Json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]},"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        # [char]92 is a backslash: the key is the JSON escape for 'R' followed by 'EM_T', which parses as REM_T.
        @{ Label = 'an escaped entry key'; Json = '{"schemaVersion":1,"executables":{"' + [char]92 + 'u0052EM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'an entry key with a space'; Json = '{"schemaVersion":1,"executables":{"REM T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'a case-only duplicate entry key'; Json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]},"rem_t":{"file":"whoami.exe","arguments":[]}}}' }
        # ConvertFrom-Json accepts the following on both editions or on PowerShell 7 (probe 6); the raw-text check refuses them.
        @{ Label = 'an unquoted duplicate entry key'; Json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]},REM_T:{"file":"whoami.exe","arguments":["/user"]}}}' }
        @{ Label = 'an unquoted numeric duplicate key'; Json = '{"schemaVersion":1,"executables":{"123":{"file":"whoami.exe","arguments":[]},123:{"file":"whoami.exe","arguments":["/user"]}}}' }
        @{ Label = 'a single-quoted key'; Json = '{"schemaVersion":1,"executables":{''REM_T'':{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'a line comment'; Json = "{`"schemaVersion`":1, // note`n`"executables`":{`"REM_T`":{`"file`":`"whoami.exe`",`"arguments`":[]}}}" }
        @{ Label = 'a block comment'; Json = '{"schemaVersion":1, /* note */ "executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
        @{ Label = 'a NaN value'; Json = '{"schemaVersion":NaN,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}' }
    ) {
        $allow = New-TestFile -Name 'allow-shape.json' -Content $Json
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses every executable when the allowlist file is missing' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath (Join-Path $TestDrive 'no-such-allow.json') -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses a long digit run followed by a stray character without stalling' {
        # Digits then 'x': with a backtracking number pattern the scan took 2.3 s at 24 digits and over 5 s at 40 (probe 7, pwsh 7.6.11).
        $allow = New-TestFile -Name 'allow-digits.json' -Content ('{"schemaVersion":' + ('1' * 26) + 'x}')
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $timer.Stop()
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        $timer.ElapsedMilliseconds | Should -BeLessThan 2000
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'reads a relative allowlist path from the PowerShell location' {
        New-TestFile -Name 'allow-relative.json' -Content $script:WhoAllow | Out-Null
        # Premise: the process directory is not the PowerShell location, so a read that ignored the location would miss the file.
        [System.Environment]::CurrentDirectory | Should -Not -Be ([System.IO.Path]::GetFullPath($TestDrive))
        Push-Location $TestDrive
        try {
            $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath 'allow-relative.json' -LogPath $script:Log -Confirm:$false
        } finally {
            Pop-Location
        }
        $result.Status | Should -BeExactly 'Success'
        Should -Invoke Start-Process -Times 1 -Exactly
    }

    It 'refuses an entry file spelled <Label>' -ForEach @(
        @{ Label = 'with a traversal'; File = '..\\whoami.exe' }
        @{ Label = 'as a full path'; File = 'C:\\Windows\\System32\\whoami.exe' }
        @{ Label = 'with a wildcard'; File = 'who*.exe' }
        @{ Label = 'with a trailing dot'; File = 'whoami.exe.' }
        @{ Label = 'with a trailing space'; File = 'whoami.exe ' }
        @{ Label = 'with a trailing newline'; File = 'whoami.exe\n' }
        @{ Label = 'with an upper-case extension'; File = 'whoami.EXE' }
        @{ Label = 'as a batch file'; File = 'whoami.bat' }
        @{ Label = 'in quotes'; File = '\"whoami.exe\"' }
    ) {
        $allow = New-TestFile -Name 'allow-file.json' -Content ('{"schemaVersion":1,"executables":{"REM_T":{"file":"' + $File + '","arguments":[]}}}')
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses an argument list <Label>' -ForEach @(
        @{ Label = 'holding a space'; Arguments = '["a b"]' }
        @{ Label = 'holding a quote'; Arguments = '["\"/q\""]' }
        @{ Label = 'holding a trailing newline'; Arguments = '["/q\n"]' }
        @{ Label = 'holding a number'; Arguments = '[1]' }
        @{ Label = 'holding 17 elements'; Arguments = '["a","b","c","d","e","f","g","h","i","j","k","l","m","n","o","p","q"]' }
        @{ Label = 'holding a 65-character element'; Arguments = '["' + ('a' * 65) + '"]' }
    ) {
        $allow = New-TestFile -Name 'allow-args.json' -Content ('{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":' + $Arguments + '}}}')
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'AllowlistInvalid'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'accepts 16 arguments and a 64-character argument' {
        $sixteen = @(1..15 | ForEach-Object { "a$_" }) + ('b' * 64)
        $json = '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[' + (($sixteen | ForEach-Object { '"' + $_ + '"' }) -join ',') + ']}}}'
        $allow = New-TestFile -Name 'allow-16.json' -Content $json
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { @($ArgumentList).Count -eq 16 -and $ArgumentList[15] -ceq ('b' * 64) }
    }

    It 'reads the shipped allowlist beside the executor, whatever the location (built-in REM_RunDiskCleanup)' {
        $cleanmgr = Join-Path $script:SysDir 'cleanmgr.exe'
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -ceq $cleanmgr }
        $action = New-TestAction -Id 'REM_RunDiskCleanup' -Target 'cleanmgr.exe' -Params @{ Args = '/sagerun:1' }
        Push-Location $TestDrive
        try {
            $result = Start-RemediationAction -ApprovedAction $action -LogPath $script:Log -Confirm:$false
        } finally {
            Pop-Location
        }
        $result.Status | Should -BeExactly 'Success'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -ceq $cleanmgr }
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -ceq $cleanmgr -and @($ArgumentList).Count -eq 1 -and $ArgumentList[0] -ceq '/sagerun:1'
        }
    }

    It 'ships exactly one allowlisted executable' {
        $shipped = Get-Content -LiteralPath (Join-Path $script:SrcRoot 'remediation\actions\allowlist.json') -Raw | ConvertFrom-Json
        @($shipped.executables.PSObject.Properties.Name) | Should -Be @('REM_RunDiskCleanup')
        $shipped.executables.REM_RunDiskCleanup.file | Should -BeExactly 'cleanmgr.exe'
        @($shipped.executables.REM_RunDiskCleanup.arguments) | Should -Be @('/sagerun:1')
    }
}

Describe 'Start-RemediationAction: really launches an allowlisted executable' {
    It 'runs whoami.exe with no arguments and reads its exit code' {
        Test-Path -LiteralPath $script:Who -PathType Leaf | Should -BeTrue
        $allow = New-TestFile -Name 'allow-real.json' -Content '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":[]}}}'
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        $result.ExitCode | Should -Be 0
        $result.PolicyRefusal | Should -BeNullOrEmpty
    }
}

Describe 'Start-RemediationAction: backup before the action' {
    BeforeEach {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
        $script:Allow = New-TestFile -Name 'allow.json' -Content $script:WhoAllow
        $script:Stub = New-TestFile -Name 'stub-backup.ps1' -Content $script:StubBackup
        $script:Item = New-TestFile -Name 'item.txt' -Content 'state'
        $script:Items = @(@{ Type = 'File'; Path = $script:Item })
    }

    It 'refuses a backup with <Label>' -ForEach @(
        @{ Label = 'no items'; Empty = $false }, @{ Label = 'an empty item list'; Empty = $true }
    ) {
        $params = @{ ApprovedAction = (New-TestAction); ActionAllowlistPath = $script:Allow; LogPath = $script:Log; Confirm = $false
            BackupStateBeforeExecution = $true; BackupPath = (Join-Path $TestDrive 'bk'); BackupScriptPath = $script:Stub }
        if ($Empty) { $params.BackupItems = @() }
        $result = Start-RemediationAction @params
        $result.PolicyRefusal | Should -BeExactly 'BackupItemsMissing'
        $result.BackupSuccessful | Should -BeFalse
        $global:Pr49BackupCalls | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'builds the default backup folder only from a plain action id (<Id>)' -ForEach @(
        @{ Id = '..\..\..\Windows\Temp\x' }, @{ Id = 'C:\x' }, @{ Id = 'a/b' }, @{ Id = '*' }, @{ Id = 'REM T' }
    ) {
        $allow = New-TestFile -Name 'allow-id.json' -Content $script:WhoAllow
        $action = New-TestAction -Id $Id -Type 'Manual' -Target ''
        $result = Start-RemediationAction -ApprovedAction $action -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupScriptPath $script:Stub -ActionAllowlistPath $allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'BackupPathInvalid'
        $result.BackupSuccessful | Should -BeFalse
        $result.BackupPathUsed | Should -BeNullOrEmpty
        $global:Pr49BackupCalls | Should -Be 0
    }

    It 'builds the default backup folder under ProgramData for a plain id' {
        $action = New-TestAction -Id 'REM_T' -Type 'Manual' -Target ''
        $result = Start-RemediationAction -ApprovedAction $action -BackupStateBeforeExecution $true -BackupScriptPath $script:Stub -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'BackupItemsMissing'
        $result.BackupPathUsed | Should -MatchExactly '^C:\\ProgramData\\AzureArcFramework\\Backups\\REM_T_\d{14}\z'
    }

    It 'refuses a backup folder that <Label>' -ForEach @(
        @{ Label = 'sits under a file'; Case = 'under-file' }
        @{ Label = 'is a file'; Case = 'is-file' }
        @{ Label = 'denies writing'; Case = 'deny' }
        @{ Label = 'is on a drive that does not exist'; Case = 'no-drive' }
        @{ Label = 'is not a file system path'; Case = 'registry' }
    ) {
        $target = Join-Path $TestDrive "bk-$Case"
        $denyRule = $null
        $savedDirectory = [System.Environment]::CurrentDirectory
        switch ($Case) {
            'no-drive' {
                $used = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() }) + @(Get-PSDrive | ForEach-Object { $_.Name.ToUpperInvariant() })
                $letter = @([char[]]'QRSTUVWXYZ' | Where-Object { $used -notcontains [string]$_ })[0]
                $target = "${letter}:\pr49-backup"
            }
            'registry' { $target = 'HKCU:\Software\pr49-backup-target' }
            'under-file' { $target = Join-Path (New-TestFile -Name 'plain.txt' -Content 'x') 'sub' }
            'is-file' { $target = New-TestFile -Name 'bk-file.txt' -Content 'x' }
            'deny' {
                New-Item -ItemType Directory -Path $target | Out-Null
                $acl = Get-Acl -LiteralPath $target
                $denyRule = [System.Security.AccessControl.FileSystemAccessRule]::new(
                    [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
                    [System.Security.AccessControl.FileSystemRights]::CreateFiles,
                    [System.Security.AccessControl.AccessControlType]::Deny)
                $acl.AddAccessRule($denyRule)
                Set-Acl -LiteralPath $target -AclObject $acl
            }
        }
        try {
            # A planted path check could create a relative folder under the process directory; keep that inside TestDrive.
            [System.Environment]::CurrentDirectory = $TestDrive
            $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath $target -BackupScriptPath $script:Stub -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        } finally {
            [System.Environment]::CurrentDirectory = $savedDirectory
            if ($denyRule) {
                $acl = Get-Acl -LiteralPath $target
                [void]$acl.RemoveAccessRule($denyRule)
                Set-Acl -LiteralPath $target -AclObject $acl
            }
        }
        if ($Case -eq 'registry') { Test-Path -LiteralPath 'HKCU:\Software\pr49-backup-target' | Should -BeFalse }
        $result.PolicyRefusal | Should -BeExactly 'BackupTargetNotWritable'
        $result.BackupSuccessful | Should -BeFalse
        $global:Pr49BackupCalls | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses a backup folder reached through a junction' {
        $real = Join-Path $TestDrive 'real'
        New-Item -ItemType Directory -Path $real | Out-Null
        $junction = Join-Path $TestDrive 'jn'
        New-Item -ItemType Junction -Path $junction -Target $real | Out-Null
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath (Join-Path $junction 'bk') -BackupScriptPath $script:Stub -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'BackupTargetReparsePoint'
        @(Get-ChildItem -LiteralPath $real -Force).Count | Should -Be 0
        $global:Pr49BackupCalls | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses when the backup script is missing' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath (Join-Path $TestDrive 'bk') -BackupScriptPath (Join-Path $TestDrive 'no-backup.ps1') -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'BackupScriptMissing'
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses a backup script that defines no Backup-OperationState, even with one already loaded' {
        function global:Backup-OperationState { $global:Pr49BackupCalls++; [PSCustomObject]@{ Status = 'Success' } }
        try {
            $empty = New-TestFile -Name 'empty-backup.ps1' -Content '$null = 1'
            $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath (Join-Path $TestDrive 'bk') -BackupScriptPath $empty -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        } finally {
            Remove-Item -Path Function:global:Backup-OperationState -ErrorAction SilentlyContinue
        }
        $result.PolicyRefusal | Should -BeExactly 'BackupScriptInvalid'
        $global:Pr49BackupCalls | Should -Be 0
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses the action when the backup <Label>' -ForEach @(
        @{ Label = 'throws'; Return = { throw 'backup boom' } }
        @{ Label = 'reports PartialSuccess'; Return = { [PSCustomObject]@{ Status = 'PartialSuccess' } } }
        @{ Label = 'reports Failed'; Return = { [PSCustomObject]@{ Status = 'Failed' } } }
        @{ Label = 'reports success in lower case'; Return = { [PSCustomObject]@{ Status = 'success' } } }
        @{ Label = 'returns nothing'; Return = { } }
        @{ Label = 'returns a string'; Return = { 'Success' } }
        @{ Label = 'returns a hashtable'; Return = { @{ Status = 'Success' } } }
        @{ Label = 'returns noise before a success'; Return = { 'noise'; [PSCustomObject]@{ Status = 'Success' } } }
        @{ Label = 'returns a failure before a success'; Return = { [PSCustomObject]@{ Status = 'Failed' }; [PSCustomObject]@{ Status = 'Success' } } }
    ) {
        $global:Pr49BackupReturn = $Return
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath (Join-Path $TestDrive 'bk') -BackupScriptPath $script:Stub -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.PolicyRefusal | Should -BeExactly 'BackupFailed'
        $result.BackupSuccessful | Should -BeFalse
        $global:Pr49BackupCalls | Should -Be 1
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'does not count an existing backup folder as a backup' {
        $global:Pr49BackupReturn = { throw 'backup boom' }
        $target = Join-Path $TestDrive 'bk-existing'
        New-Item -ItemType Directory -Path $target | Out-Null
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath $target -BackupScriptPath $script:Stub -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'BackupFailed'
        $result.BackupSuccessful | Should -BeFalse
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'makes no backup for an action the policy refuses' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction -Type 'Script' -Target 'x.ps1') -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath (Join-Path $TestDrive 'bk') -BackupScriptPath $script:Stub -LogPath $script:Log -Confirm:$false
        $result.PolicyRefusal | Should -BeExactly 'ScriptDisabled'
        $result.BackupPerformed | Should -BeFalse
        $global:Pr49BackupCalls | Should -Be 0
    }

    It 'backs up the caller''s items with the shipped Backup-OperationState, then runs the action' {
        $target = Join-Path $TestDrive 'bk-real'
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath $target -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        $result.PolicyRefusal | Should -BeNullOrEmpty
        $result.BackupPerformed | Should -BeTrue
        $result.BackupSuccessful | Should -BeTrue
        $copies = @(Get-ChildItem -LiteralPath (Join-Path $target 'Before_REM_T') -Recurse -File -Filter 'item.txt')
        $copies.Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $target -Force -Filter '.write-probe-*').Count | Should -Be 0
        [System.IO.File]::ReadAllText($script:Log) | Should -Match 'Backup-OperationState finished for OperationId'
        Should -Invoke Start-Process -Times 1 -Exactly
    }

    It 'passes <Label> through to Backup-OperationState' -ForEach @(
        @{ Label = '-BackupCompress'; Keep = $false }, @{ Label = '-BackupCompress -BackupKeepUncompressed'; Keep = $true }
    ) {
        $target = Join-Path $TestDrive "bk-zip-$Keep"
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems $script:Items -BackupPath $target -BackupCompress -BackupKeepUncompressed:$Keep -ActionAllowlistPath $script:Allow -LogPath $script:Log -Confirm:$false
        $result.BackupSuccessful | Should -BeTrue
        $versionRoot = Join-Path $target 'Before_REM_T'
        @(Get-ChildItem -LiteralPath $versionRoot -Filter '*.zip').Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $versionRoot -Directory).Count | Should -Be ([int]$Keep)
    }
}

Describe 'Start-RemediationAction: -WhatIf' {
    BeforeEach {
        Mock Start-Process { [PSCustomObject]@{ ExitCode = 0 } }
    }

    It 'runs no backup and no launch, and creates no backup folder' {
        $allow = New-TestFile -Name 'allow.json' -Content $script:WhoAllow
        $stub = New-TestFile -Name 'stub-backup.ps1' -Content $script:StubBackup
        $global:Pr49BackupReturn = { [System.IO.File]::WriteAllText($global:Pr49Sentinel, 'x'); [PSCustomObject]@{ Status = 'Success' } }
        $target = Join-Path $TestDrive 'bk-whatif'
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -BackupStateBeforeExecution $true -BackupItems @(@{ Type = 'File'; Path = $allow }) -BackupPath $target -BackupScriptPath $stub -ActionAllowlistPath $allow -LogPath $script:Log -WhatIf
        $result.Status | Should -BeExactly 'SkippedWhatIf'
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
        $global:Pr49BackupCalls | Should -Be 0
        Test-Path -LiteralPath $target | Should -BeFalse
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'does not read the allowlist' {
        $result = Start-RemediationAction -ApprovedAction (New-TestAction) -ActionAllowlistPath (Join-Path $TestDrive 'no-such-allow.json') -LogPath $script:Log -WhatIf
        $result.Status | Should -BeExactly 'SkippedWhatIf'
        $result.PolicyRefusal | Should -BeNullOrEmpty
    }
}

Describe 'Test-RemediationResult: refused validation steps' {
    BeforeAll {
        function global:Invoke-Pr49Sentinel { [System.IO.File]::WriteAllText($global:Pr49Sentinel, 'x'); 'Success' }
    }

    It 'refuses a <Type> step and runs nothing' -ForEach @(
        @{ Type = 'ScriptExecutionCheck'; Kind = 'script' }
        @{ Type = 'scriptexecutioncheck'; Kind = 'script' }
        @{ Type = 'FunctionCall'; Kind = 'function' }
        @{ Type = 'functioncall'; Kind = 'function' }
    ) {
        $target = if ($Kind -eq 'script') { New-TestFile -Name 'check.ps1' -Content "[System.IO.File]::WriteAllText('$global:Pr49Sentinel', 'x'); 'Success'" } else { 'Invoke-Pr49Sentinel' }
        $step = [PSCustomObject]@{ ValidationStepId = 'VS1'; Description = 'd'; ValidationType = $Type; ValidationTarget = $target; ExpectedResult = 'Success'; Parameters = @{} }
        $report = Test-RemediationResult -ValidationSteps @($step) -LogPath $script:Log
        $report.OverallValidationStatus | Should -BeExactly 'Failed'
        $report.ValidationStepResults[0].Status | Should -BeExactly 'Failed'
        $report.ValidationStepResults[0].ActualResult | Should -BeExactly 'RefusedByPolicy'
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
    }

    It 'refuses a step whose type is an array holding a refused type' {
        $checkPath = New-TestFile -Name 'check-array.ps1' -Content "[System.IO.File]::WriteAllText('$global:Pr49Sentinel', 'x')"
        $step = [PSCustomObject]@{ ValidationStepId = 'VS2'; Description = 'd'; ValidationType = @('ManualCheck', 'ScriptExecutionCheck'); ValidationTarget = $checkPath; ExpectedResult = ''; Parameters = @{} }
        $report = Test-RemediationResult -ValidationSteps @($step) -LogPath $script:Log
        $report.OverallValidationStatus | Should -BeExactly 'Failed'
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
    }

    It 'still runs a ServiceStateCheck beside a refused step' {
        Mock Get-Service { [PSCustomObject]@{ Name = 'himds'; Status = 'Running' } }
        $steps = @(
            [PSCustomObject]@{ ValidationStepId = 'VS3'; Description = 'd'; ValidationType = 'ServiceStateCheck'; ValidationTarget = 'himds'; ExpectedResult = 'Running'; Parameters = @{} }
            [PSCustomObject]@{ ValidationStepId = 'VS4'; Description = 'd'; ValidationType = 'FunctionCall'; ValidationTarget = 'Invoke-Pr49Sentinel'; ExpectedResult = ''; Parameters = @{} }
        )
        $report = Test-RemediationResult -ValidationSteps $steps -LogPath $script:Log
        $report.ValidationStepResults[0].Status | Should -BeExactly 'Success'
        $report.OverallValidationStatus | Should -BeExactly 'Failed'
        Test-Path -LiteralPath $global:Pr49Sentinel | Should -BeFalse
        Should -Invoke Get-Service -Times 1 -Exactly
    }
}

}

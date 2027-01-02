# The Python executable guard shared by Get-PredictiveInsights and Start-AIRemediationWorkflow (PR-117).
# CreateProcess starts a .bat or .cmd file through cmd.exe, which does not honour the argument quoting
# that ConvertTo-NativeArgumentString applies, so a batch-file "python" would let a crafted argument run
# a command (PR-51). PR-51 refused batch files in Get-PredictiveInsights only; the remediation workflow
# launched -PythonExecutable unchecked. Resolve-NativeExecutable now holds the check for both callers.
# Start-Process started python.bat with trailing dots or whitespace appended, Unicode spaces such as
# U+2002 included, so the check trims them; a control character is refused outright (no Windows file
# name holds U+0000-U+001F; U+007F-U+009F are refused as well), and so is a path holding a wildcard
# character, which Start-Process would expand.
# Every shim writes a marker when it runs at all. Each It restores PATH and PATHEXT before and after.

BeforeAll {
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    $script:HelperPath = Join-Path $script:SrcRoot 'utils\Resolve-NativeExecutable.ps1'

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'NativeExecutableGuard tests need python.exe on PATH (outside WindowsApps).' }

    $script:SavedPath = [Environment]::GetEnvironmentVariable('PATH', 'Process')
    $script:SavedPathExt = [Environment]::GetEnvironmentVariable('PATHEXT', 'Process')

    $script:Marker = Join-Path $TestDrive 'bat-ran.txt'
    $shimText = "@echo ran>> `"$script:Marker`""
    # bin: the batch shims. upper: one shim named PYTHON.BAT on disk. wild: python.bat alone, for wildcards.
    $script:Dirs = @{}
    foreach ($dirName in 'bin', 'upper', 'wild', 'exe1', 'exe2', 'x.cmd', 'brk') {
        $script:Dirs[$dirName] = Join-Path $TestDrive $dirName
        New-Item -ItemType Directory -Path $script:Dirs[$dirName] -Force | Out-Null
    }
    foreach ($shim in 'python.bat', 'python.CMD', 'pr117py.bat') {
        Set-Content -Path (Join-Path $script:Dirs['bin'] $shim) -Encoding ascii -Value $shimText
    }
    Set-Content -Path (Join-Path $script:Dirs['upper'] 'PYTHON.BAT') -Encoding ascii -Value $shimText
    Set-Content -Path (Join-Path $script:Dirs['wild'] 'python.bat') -Encoding ascii -Value $shimText
    # Text files named .exe: Get-Command resolves them by name; nothing here starts them.
    foreach ($dirName in 'exe1', 'exe2') {
        Set-Content -Path (Join-Path $script:Dirs[$dirName] 'pr117exe.exe') -Value 'not a PE image'
    }
    Set-Content -Path (Join-Path $script:Dirs['x.cmd'] 'python.exe') -Value 'not a PE image'
    # brk: python.bat beside a file literally named python.[b]at. Windows PowerShell 5.1 resolved the
    # escaped spelling to that file, and Start-Process then expanded its [b] to python.bat (PR-117 probe 9).
    Set-Content -Path (Join-Path $script:Dirs['brk'] 'python.bat') -Encoding ascii -Value $shimText
    Set-Content -LiteralPath (Join-Path $script:Dirs['brk'] 'python.[b]at') -Value 'not a program'

    function Restore-GuardEnvironment {
        [Environment]::SetEnvironmentVariable('PATH', $script:SavedPath, 'Process')
        [Environment]::SetEnvironmentVariable('PATHEXT', $script:SavedPathExt, 'Process')
    }

    # Builds a name from a folder key, a leaf and trailing code points; Prefix/Suffix add literal text.
    function Get-GuardName {
        param([string]$Folder, [string]$Leaf, [int[]]$Tail = @(), [string]$Prefix = '', [string]$Suffix = '')
        $name = if ($Folder) { Join-Path $script:Dirs[$Folder] $Leaf } else { $Leaf }
        $tailText = -join @($Tail | ForEach-Object { [string][char]$_ })
        $Prefix + $name + $tailText + $Suffix
    }

    # The first application Get-Command finds for a name, as the guard sees it.
    function Get-FirstApplication {
        param([string]$Name)
        Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty Source
    }
}

AfterAll {
    [Environment]::SetEnvironmentVariable('PATH', $script:SavedPath, 'Process')
    [Environment]::SetEnvironmentVariable('PATHEXT', $script:SavedPathExt, 'Process')
}

Describe 'Resolve-NativeExecutable' {
    BeforeAll {
        . $script:HelperPath
    }

    BeforeEach { Restore-GuardEnvironment }
    AfterEach { Restore-GuardEnvironment }

    It 'returns an empty name unchanged' {
        Resolve-NativeExecutable -Name '' | Should -BeExactly ''
    }

    It 'returns a name of spaces unchanged' {
        Resolve-NativeExecutable -Name '   ' | Should -BeExactly '   '
    }

    It 'returns a name that does not resolve unchanged' {
        Get-FirstApplication -Name 'pr117-no-such-python' | Should -BeNullOrEmpty
        Resolve-NativeExecutable -Name 'pr117-no-such-python' | Should -BeExactly 'pr117-no-such-python'
    }

    It 'returns the full path that a bare name resolves to' {
        $env:PATH = "$($script:Dirs['exe1']);$script:SavedPath"
        $expected = Join-Path $script:Dirs['exe1'] 'pr117exe.exe'
        Get-FirstApplication -Name 'pr117exe' | Should -BeExactly $expected
        $resolved = Resolve-NativeExecutable -Name 'pr117exe'
        $resolved | Should -BeOfType [string]
        $resolved | Should -BeExactly $expected
    }

    It 'returns one path, the first, when two PATH folders hold the name' {
        $env:PATH = "$($script:Dirs['exe1']);$($script:Dirs['exe2']);$script:SavedPath"
        @(Get-Command -Name 'pr117exe' -CommandType Application -ErrorAction SilentlyContinue).Count | Should -Be 2
        $resolved = @(Resolve-NativeExecutable -Name 'pr117exe')
        $resolved.Count | Should -Be 1
        $resolved[0] | Should -BeExactly (Join-Path $script:Dirs['exe1'] 'pr117exe.exe')
    }

    It 'accepts python.exe in a folder whose name ends in .cmd' {
        $exe = Join-Path $script:Dirs['x.cmd'] 'python.exe'
        Resolve-NativeExecutable -Name $exe | Should -BeExactly $exe
    }

    It 'refuses the batch file <Case>' -ForEach @(
        @{ Case = 'python.bat'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @() }
        @{ Case = 'python.CMD'; Folder = 'bin'; Leaf = 'python.CMD'; Tail = @() }
        @{ Case = 'PYTHON.BAT on disk'; Folder = 'upper'; Leaf = 'PYTHON.BAT'; Tail = @() }
        @{ Case = 'with a trailing dot'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x2E) }
        @{ Case = 'with a trailing space'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x20) }
        @{ Case = 'with a trailing dot, space and dot'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x2E, 0x20, 0x2E) }
        @{ Case = 'with a trailing U+00A0'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0xA0) }
        @{ Case = 'with a trailing U+2002'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x2002) }
        @{ Case = 'with a trailing U+3000'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x3000) }
        @{ Case = 'with a trailing U+1680'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x1680) }
        @{ Case = 'matched by python.?at'; Folder = 'wild'; Leaf = 'python.?at'; Tail = @() }
        @{ Case = 'matched by python.b[a]t'; Folder = 'wild'; Leaf = 'python.b[a]t'; Tail = @() }
        @{ Case = 'matched by pyth*'; Folder = 'wild'; Leaf = 'pyth*'; Tail = @() }
        @{ Case = 'that does not exist'; Folder = 'bin'; Leaf = 'missing.bat'; Tail = @() }
    ) {
        $exe = Get-GuardName -Folder $Folder -Leaf $Leaf -Tail $Tail
        { Resolve-NativeExecutable -Name $exe } | Should -Throw -ExpectedMessage "Python executable '*' is a batch file;*"
    }

    It 'refuses a bare name that PATH resolves to a batch file' {
        $env:PATH = "$($script:Dirs['bin']);$script:SavedPath"
        Get-FirstApplication -Name 'pr117py' | Should -BeExactly (Join-Path $script:Dirs['bin'] 'pr117py.bat')
        { Resolve-NativeExecutable -Name 'pr117py' } | Should -Throw -ExpectedMessage "Python executable '*pr117py.bat' is a batch file;*"
    }

    It 'refuses an escaped bracket spelling that resolves to a file named python.[b]at' {
        $exe = Get-GuardName -Folder 'brk' -Leaf 'python.`[b`]at'
        { Resolve-NativeExecutable -Name $exe } | Should -Throw -ExpectedMessage "Python executable '*' holds a wildcard character*"
    }

    It 'refuses a name that holds a wildcard and resolves to nothing' {
        Get-FirstApplication -Name 'pr117-nothing*' | Should -BeNullOrEmpty
        $thrown = { Resolve-NativeExecutable -Name 'pr117-nothing*' } |
            Should -Throw -ExpectedMessage "Python executable 'pr117-nothing*' holds a wildcard character*" -PassThru
        # Two commands show this message, and only one of them starts Python with Start-Process.
        $thrown.Exception.Message | Should -Not -BeLike '*Start-Process*'
    }

    It 'refuses a quoted path' {
        $exe = Get-GuardName -Folder 'bin' -Leaf 'python.bat' -Prefix '"' -Suffix '"'
        { Resolve-NativeExecutable -Name $exe } | Should -Throw -ExpectedMessage "Python executable '*' contains a double quote*"
    }

    It 'refuses a name holding <Case> without echoing it' -ForEach @(
        @{ Case = 'a trailing TAB'; Leaf = 'python.bat'; Tail = @(0x09) }
        @{ Case = 'a trailing LF'; Leaf = 'python.bat'; Tail = @(0x0A) }
        @{ Case = 'a trailing CR LF'; Leaf = 'python.bat'; Tail = @(0x0D, 0x0A) }
        @{ Case = 'a trailing U+0085'; Leaf = 'python.bat'; Tail = @(0x85) }
        @{ Case = 'a trailing U+009F'; Leaf = 'python.bat'; Tail = @(0x9F) }
        @{ Case = 'U+0001 inside'; Leaf = 'pyt{0}hon.exe'; Tail = @() }
        @{ Case = 'only a TAB'; Leaf = ''; Tail = @(0x09) }
    ) {
        # Data values stay printable: Pester writes them into its XML report when the block's setup
        # fails, and XML refuses U+0001 (the whole report is then lost). {0} becomes U+0001 here.
        $leafText = $Leaf -f [string][char]1
        $exe = if ($leafText) { Get-GuardName -Folder 'bin' -Leaf $leafText -Tail $Tail } else { Get-GuardName -Leaf '' -Tail $Tail }
        $thrown = { Resolve-NativeExecutable -Name $exe } |
            Should -Throw -ExpectedMessage 'Python executable contains a control character*' -PassThru
        $thrown.Exception.Message | Should -Not -Match '[\x00-\x1F\x7F-\x9F]'
    }

    It 'refuses a quoted name that ends in LF as a control character, without echoing it' {
        $exe = Get-GuardName -Folder 'bin' -Leaf 'python.bat' -Tail @(0x0A) -Prefix '"' -Suffix '"'
        $thrown = { Resolve-NativeExecutable -Name $exe } |
            Should -Throw -ExpectedMessage 'Python executable contains a control character*' -PassThru
        $thrown.Exception.Message | Should -Not -Match '[\x00-\x1F\x7F-\x9F]'
    }
}

Describe 'Start-AIRemediationWorkflow: Python executable guard' {
    BeforeAll {
        # The workflow must load the helpers itself; nothing in this block defines them.
        Get-Command -Name Resolve-NativeExecutable -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Get-Command -Name Test-ModelDirectoryTrust -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        . (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')

        $script:EngineDir = Join-Path $TestDrive 'engine'
        New-Item -ItemType Directory -Path $script:EngineDir -Force | Out-Null
        $script:Echo = Join-Path $script:EngineDir 'echo_engine.py'
        Set-Content -Path $script:Echo -Encoding ascii -Value @(
            'import json, sys'
            'sys.stdout.write(json.dumps({"argv": sys.argv[1:]}))'
        )
        $script:StubDir = Join-Path $TestDrive 'stubs'
        New-Item -ItemType Directory -Path $script:StubDir -Force | Out-Null
        # Stage doubles define the stage's function and nothing else: the workflow loads only such files (PR-50).
        Set-Content -Path (Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1') -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    @([PSCustomObject]@{ cpu = 0.4; memory = 0.2; error_count = 0 })
}
'@
        Set-Content -Path (Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1') -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @()
}
'@
        Set-Content -Path (Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1') -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @([PSCustomObject]@{
        MatchedIssueId          = 'ServiceRestartLoop'
        PatternSeverity         = 'High'
        SuggestedRemediationId  = 'REM_RestartService_Generic'
        MatchedIssueDescription = 'Service restart loop detected'
    })
}
'@
        $script:ActionRan = Join-Path $script:StubDir 'action-ran.txt'
        Set-Content -Path (Join-Path $script:StubDir 'Start-RemediationAction-ok.ps1') -Value @'
function Start-RemediationAction {
    param($ApprovedAction, [string]$LogPath)
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'action-ran.txt') -Value 'ran'
    [PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Success'; Output = 'ok'; Errors = '' }
}
'@

        # -PythonExecutable is passed only when $Exe is given; -Empty passes ''.
        function Invoke-GuardWorkflow {
            param([string]$Exe, [switch]$Empty, [switch]$NoTelemetry, [hashtable]$Extra = @{})
            $log = Join-Path $TestDrive ("guard-{0}.log" -f [guid]::NewGuid().ToString('N'))
            $parameters = @{
                InputData                  = @([PSCustomObject]@{ ServerName = 'INPUT-SRV'; cpu_usage = 0.7 })
                RemediationMode            = 'Automatic'
                ServerName                 = 'GUARD-SRV'
                ConvertToAIFeaturesPath    = Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1'
                GetAIRecommendationsPath   = Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1'
                FindIssuePatternsPath      = Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1'
                GetRemediationActionPath   = Join-Path $script:StubDir 'Get-RemediationAction-missing.ps1'
                StartRemediationActionPath = Join-Path $script:StubDir 'Start-RemediationAction-ok.ps1'
                AIEngineScriptPath         = $script:Echo
                LogPath                    = $log
            }
            if ($Exe) { $parameters.PythonExecutable = $Exe }
            if ($Empty) { $parameters.PythonExecutable = '' }
            if (-not $NoTelemetry) { $parameters.EnableRemediationTelemetry = $true }
            foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
            $result = Start-AIRemediationWorkflow @parameters
            $lines = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log })
            [pscustomobject]@{ Result = $result; Log = $lines }
        }

        function Get-LogMatchCount {
            param($Run, [string]$Text)
            @($Run.Log | Where-Object { $_.Contains($Text) }).Count
        }

        # A working interpreter, for the status every refusal row must match; the first It checks this run.
        $script:Control = Invoke-GuardWorkflow -Exe $script:Python
        $script:ControlStatus = $script:Control.Result.OverallStatus
    }

    BeforeEach {
        Restore-GuardEnvironment
        Remove-Item -LiteralPath $script:Marker, $script:ActionRan -ErrorAction SilentlyContinue
    }
    AfterEach { Restore-GuardEnvironment }

    It 'sends telemetry through a python.exe interpreter (the control the refusal rows compare with)' {
        @($script:Control.Result.RemediationTelemetryResponses).Count | Should -Be 1
        @($script:Control.Log | Where-Object { $_.Contains('Remediation telemetry skipped;') }).Count | Should -Be 0
        $script:ControlStatus | Should -Not -BeNullOrEmpty
    }

    It 'refuses <Case> before Start-Process and still runs the action' -ForEach @(
        @{ Case = 'python.bat'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'python.CMD'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.CMD'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'PYTHON.BAT on disk'; Mode = 'Path'; Folder = 'upper'; Leaf = 'PYTHON.BAT'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing dot'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x2E); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing space'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x20); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing U+00A0'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0xA0); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing U+2002'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x2002); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing U+3000'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x3000); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing U+1680'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x1680); Kind = 'is a batch file' }
        @{ Case = 'python.bat with a trailing TAB'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x09); Kind = 'contains a control character' }
        @{ Case = 'python.bat with a trailing LF'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x0A); Kind = 'contains a control character' }
        @{ Case = 'python.bat with a trailing CR LF'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x0D, 0x0A); Kind = 'contains a control character' }
        @{ Case = 'python.bat with a trailing U+0085'; Mode = 'Path'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(0x85); Kind = 'contains a control character' }
        @{ Case = 'a quoted python.bat'; Mode = 'Quoted'; Folder = 'bin'; Leaf = 'python.bat'; Tail = @(); Kind = 'contains a double quote' }
        @{ Case = 'python.?at'; Mode = 'Path'; Folder = 'wild'; Leaf = 'python.?at'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'python.b[a]t'; Mode = 'Path'; Folder = 'wild'; Leaf = 'python.b[a]t'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'pyth*'; Mode = 'Path'; Folder = 'wild'; Leaf = 'pyth*'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'a .bat path that does not exist'; Mode = 'Path'; Folder = 'bin'; Leaf = 'missing.bat'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'python.`[b`]at beside a file named python.[b]at'; Mode = 'Path'; Folder = 'brk'; Leaf = 'python.`[b`]at'; Tail = @(); Kind = 'holds a wildcard character' }
        @{ Case = 'a bare name PATH resolves to a batch file'; Mode = 'Bare'; Folder = 'bin'; Leaf = 'pr117py'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'the default name with python.bat first on PATH'; Mode = 'Default'; Folder = 'bin'; Leaf = 'python'; Tail = @(); Kind = 'is a batch file' }
        @{ Case = 'an empty name with python.bat first on PATH'; Mode = 'Empty'; Folder = 'bin'; Leaf = 'python'; Tail = @(); Kind = 'is a batch file' }
    ) {
        Mock Start-Process { throw 'Start-Process must not run' }
        $run = switch ($Mode) {
            'Path' { Invoke-GuardWorkflow -Exe (Get-GuardName -Folder $Folder -Leaf $Leaf -Tail $Tail) }
            'Quoted' { Invoke-GuardWorkflow -Exe (Get-GuardName -Folder $Folder -Leaf $Leaf -Prefix '"' -Suffix '"') }
            'Bare' {
                $env:PATH = "$($script:Dirs[$Folder]);$script:SavedPath"
                Get-FirstApplication -Name $Leaf | Should -BeLike '*.bat'
                Invoke-GuardWorkflow -Exe $Leaf
            }
            'Default' {
                $env:PATH = "$($script:Dirs[$Folder]);$script:SavedPath"
                Get-FirstApplication -Name $Leaf | Should -BeExactly (Join-Path $script:Dirs[$Folder] 'python.bat')
                Invoke-GuardWorkflow
            }
            'Empty' {
                $env:PATH = "$($script:Dirs[$Folder]);$script:SavedPath"
                Get-FirstApplication -Name $Leaf | Should -BeExactly (Join-Path $script:Dirs[$Folder] 'python.bat')
                Invoke-GuardWorkflow -Empty
            }
        }
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        $skipped = @($run.Log | Where-Object { $_.Contains('Remediation telemetry skipped;') })
        $skipped.Count | Should -Be 1
        $skipped[0] | Should -BeLike "*[[]WARNING[]]*$Kind*"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Test-Path -LiteralPath $script:ActionRan | Should -BeTrue
        $run.Result.OverallStatus | Should -BeExactly $script:ControlStatus
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'refuses a batch file under -ErrorAction SilentlyContinue' {
        Mock Start-Process { throw 'Start-Process must not run' }
        $run = Invoke-GuardWorkflow -Exe (Get-GuardName -Folder 'bin' -Leaf 'python.bat') -Extra @{ ErrorAction = 'SilentlyContinue' }
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped;' | Should -Be 1
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Test-Path -LiteralPath $script:ActionRan | Should -BeTrue
        $run.Result.OverallStatus | Should -BeExactly $script:ControlStatus
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'launches the full path that a bare python name resolves to' {
        $env:PATH = "$(Split-Path -Parent $script:Python);$script:SavedPath"
        $bare = [System.IO.Path]::GetFileNameWithoutExtension($script:Python)
        Get-FirstApplication -Name $bare | Should -BeExactly $script:Python
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        $run = Invoke-GuardWorkflow -Exe $bare
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped;' | Should -Be 0
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -ceq $script:Python }
    }

    It 'launches a python.exe full path exactly' {
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
        $run = Invoke-GuardWorkflow -Exe $script:Python
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped;' | Should -Be 0
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $FilePath -ceq $script:Python }
    }

    It 'still reports a name that does not resolve as a dispatch failure' {
        $run = Invoke-GuardWorkflow -Exe 'pr117-no-such-python'
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry dispatch failed' | Should -Be 1
        $run.Result.OverallStatus | Should -BeExactly $script:ControlStatus
    }

    It 'does not run a batch file named through its ::$DATA stream' {
        $run = Invoke-GuardWorkflow -Exe (Get-GuardName -Folder 'bin' -Leaf 'python.bat' -Suffix '::$DATA')
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry dispatch failed' | Should -Be 1
    }

    It 'skips telemetry with one warning for a malformed wildcard' {
        $run = Invoke-GuardWorkflow -Exe 'python['
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped;' | Should -Be 1
        $run.Result.OverallStatus | Should -BeExactly $script:ControlStatus
    }

    It 'fails the workflow before any action runs when the guard file is missing<Note>' -ForEach @(
        @{ Note = ''; Preference = $null }
        @{ Note = ', under -ErrorAction SilentlyContinue'; Preference = 'SilentlyContinue' }
    ) {
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*Resolve-NativeExecutable.ps1' }
        $extraParameters = @{}
        if ($Preference) { $extraParameters.ErrorAction = $Preference }
        $run = Invoke-GuardWorkflow -Exe $script:Python -Extra $extraParameters
        $run.Result.OverallStatus | Should -BeExactly 'FailedWithError'
        Test-Path -LiteralPath $script:ActionRan | Should -BeFalse
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*Resolve-NativeExecutable.ps1' }
    }

    It 'runs without the guard file when telemetry is off' {
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*Resolve-NativeExecutable.ps1' }
        $run = Invoke-GuardWorkflow -Exe $script:Python -NoTelemetry
        $run.Result.OverallStatus | Should -Not -Be 'FailedWithError'
        Test-Path -LiteralPath $script:ActionRan | Should -BeTrue
        Should -Invoke Test-Path -Times 0 -Exactly -ParameterFilter { $LiteralPath -like '*Resolve-NativeExecutable.ps1' }
    }

    It 'still refuses a batch file with ARC_AI_FORCE_MOCKS=1 and ARC_AI_FORCE_PYTHON_FAIL=1 set (smoke: no code reads them)' {
        $savedHooks = @{}
        foreach ($hook in 'ARC_AI_FORCE_MOCKS', 'ARC_AI_FORCE_PYTHON_FAIL') {
            $savedHooks[$hook] = [Environment]::GetEnvironmentVariable($hook, 'Process')
        }
        try {
            foreach ($hook in $savedHooks.Keys) { [Environment]::SetEnvironmentVariable($hook, '1', 'Process') }
            $env:ARC_AI_FORCE_MOCKS | Should -BeExactly '1'
            $env:ARC_AI_FORCE_PYTHON_FAIL | Should -BeExactly '1'
            Mock Start-Process { throw 'Start-Process must not run' }
            $run = Invoke-GuardWorkflow -Exe (Get-GuardName -Folder 'bin' -Leaf 'python.bat')
            Get-LogMatchCount -Run $run -Text 'Remediation telemetry skipped;' | Should -Be 1
            Test-Path -LiteralPath $script:Marker | Should -BeFalse
            Test-Path -LiteralPath $script:ActionRan | Should -BeTrue
            $run.Result.OverallStatus | Should -BeExactly $script:ControlStatus
            Should -Invoke Start-Process -Times 0 -Exactly
        }
        finally {
            foreach ($hook in $savedHooks.Keys) { [Environment]::SetEnvironmentVariable($hook, $savedHooks[$hook], 'Process') }
        }
    }
}

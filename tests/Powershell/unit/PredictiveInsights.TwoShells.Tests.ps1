# tests/Powershell/unit/PredictiveInsights.TwoShells.Tests.ps1
#
# Get-PredictiveInsights in Windows PowerShell 5.1 and in PowerShell 7, one child
# process per shell, with the module imported. R rows: the engine's exit code and
# the Python probes. H rows: the two-shell helper itself.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
}

Describe 'Get-PredictiveInsights in both shells' {
    BeforeAll {
        $support = [System.IO.Path]::Combine($PSScriptRoot, '..', '_support')
        . ([System.IO.Path]::Combine($support, 'Invoke-InBothShells.ps1'))
        . ([System.IO.Path]::Combine($support, 'New-TrustedModelDirectory.ps1'))
        $module = [System.IO.Path]::GetFullPath(
            [System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell', 'AzureArcFramework.psd1'))

        # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
        $python = @(Microsoft.PowerShell.Core\Get-Command -Name 'python.exe' -All -CommandType Application -ErrorAction SilentlyContinue |
                Microsoft.PowerShell.Core\Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' })
        if ($python.Count -eq 0) { throw 'PredictiveInsights.TwoShells tests need python.exe on PATH (outside WindowsApps).' }

        $script:Work = [System.IO.Path]::Combine([string]$TestDrive, 'twoshells')
        $build = [System.IO.Path]::Combine($script:Work, 'build')
        $null = [System.IO.Directory]::CreateDirectory($build)
        $models = New-TrustedModelDirectory -Container ([System.IO.Path]::Combine($script:Work, 'trusted'))

        $engines = @{
            'ok.py'    = 'import sys', 'sys.stderr.write("log line\n")', 'print(''{"stub": "ok"}'')'
            'exit2.py' = 'import sys', 'sys.stderr.write("engine said no\n")', 'sys.exit(2)'
            'exit1.py' = 'import sys', 'sys.exit(1)'
        }
        foreach ($name in $engines.Keys) {
            [System.IO.File]::WriteAllLines([System.IO.Path]::Combine($script:Work, $name), [string[]]$engines[$name])
        }

        # Python launchers. For --version they write to stderr and exit 0 (good) or 9009 (bad); for
        # anything else they add a line to a marker file and print their own file name as the
        # result. Only 5.1's Add-Type can write an .exe.
        $compile = @'
param([string]$Build)
$ErrorActionPreference = 'Stop'
$code = @(
    'using System; using System.IO; using System.Reflection;'
    'public static class NAME {'
    '    public static int Main(string[] a) {'
    '        if (a.Length > 0 && a[0] == "--version") { Console.Error.WriteLine("Python 3.99.0"); return EXIT; }'
    '        File.AppendAllText(Assembly.GetExecutingAssembly().Location + ".ran", "ran\n");'
    '        Console.Out.Write("{\"stub\":\"" + Path.GetFileName(Assembly.GetExecutingAssembly().Location) + "\"}");'
    '        return 0;'
    '    }'
    '}'
) -join "`n"
Add-Type -TypeDefinition $code.Replace('NAME', 'GoodLauncher').Replace('EXIT', '0') -OutputType ConsoleApplication -OutputAssembly (Join-Path $Build 'good.exe')
Add-Type -TypeDefinition $code.Replace('NAME', 'BadLauncher').Replace('EXIT', '9009') -OutputType ConsoleApplication -OutputAssembly (Join-Path $Build 'bad.exe')
'@
        $compilePath = [System.IO.Path]::Combine($script:Work, 'compile.ps1')
        [System.IO.File]::WriteAllText($compilePath, $compile)
        $compiled = Invoke-InBothShells -ScriptPath $compilePath -WorkingDirectory $script:Work -Argument @{ Build = $build } -Shell Desktop
        $good = [System.IO.Path]::Combine($build, 'good.exe')
        $bad = [System.IO.Path]::Combine($build, 'bad.exe')
        if (-not ([System.IO.File]::Exists($good) -and [System.IO.File]::Exists($bad))) {
            throw "The launchers were not compiled (TimedOut=$($compiled.TimedOut) ExitCode=$($compiled.ExitCode)): $($compiled.Error)"
        }

        $layout = @{
            'good\launcher.exe' = $good
            'bad\launcher.exe'  = $bad
            'mixed\python.exe'  = $bad
            'mixed\python3.exe' = $good
            'none\python.exe'   = $bad
            'none\python3.exe'  = $bad
        }
        foreach ($relative in $layout.Keys) {
            $target = [System.IO.Path]::Combine($script:Work, $relative)
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
            [System.IO.File]::Copy($layout[$relative], $target)
        }

        $scenarios = @'
param([string]$Module, [string]$Work, [string]$Models, [string]$Python)
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$($PSVersionTable.PSEdition).log")
Import-Module $Module -Force -WarningAction SilentlyContinue
$startPath = $env:PATH

function Invoke-Case {
    param([string]$Name, [hashtable]$With, [string]$Launchers)
    $stub = ''
    $message = ''
    $ran = 0
    $global:SeenPreference = 'not called'
    try {
        if ($Launchers) { Remove-Item -Path ([System.IO.Path]::Combine($Work, $Launchers, '*.ran')) -ErrorAction SilentlyContinue }
        $call = @{ ServerName = 'SRV'; AIModelDirectory = $Models; MaxRetries = 0; TimeoutSeconds = 60
            CorrelationId = [guid]::NewGuid().ToString('N').Substring(0, 12) }
        foreach ($key in $With.Keys) { $call[$key] = $With[$key] }
        $insights = Get-PredictiveInsights @call 2>$null 3>$null
        if ($null -ne $insights) { $stub = [string]$insights.stub }
    }
    catch { $message = $_.Exception.Message -replace 'CorrelationId: \w+', 'CorrelationId: X' }
    if ($Launchers) {
        foreach ($marker in [System.IO.Directory]::GetFiles([System.IO.Path]::Combine($Work, $Launchers), '*.ran')) {
            $ran += [System.IO.File]::ReadAllLines($marker).Length
        }
    }
    [pscustomobject]@{ Name = $Name; Stub = $stub; Message = $message; Ran = $ran; Seen = $global:SeenPreference }
}

# The caller silences errors and has no try, so a throw in the function does not stop it. This
# script runs under the helper's try, which would hide that: the call gets its own runspace.
function Invoke-SilencedCase {
    param([string]$Name, [string]$Launchers, [string]$Preference)
    $folder = [System.IO.Path]::Combine($Work, $Launchers)
    Remove-Item -Path ([System.IO.Path]::Combine($folder, '*.ran')) -ErrorAction SilentlyContinue
    $call = @{ ServerName = 'SRV'; AIModelDirectory = $Models; MaxRetries = 0; TimeoutSeconds = 60; ScriptPath = $ok
        PythonExecutable = [System.IO.Path]::Combine($folder, 'launcher.exe'); ErrorAction = $Preference }
    $shell = [powershell]::Create()
    $null = $shell.AddScript('param($Module, $Log, $Call)
        $global:AzureArcFramework_LogPath = $Log
        Import-Module $Module -WarningAction SilentlyContinue
        $null = Get-PredictiveInsights @Call 2>$null 3>$null').AddArgument($Module).AddArgument($global:AzureArcFramework_LogPath).AddArgument($call)
    $message = ''
    try { $null = $shell.Invoke() } catch { $message = $_.Exception.InnerException.Message } finally { $shell.Dispose() }
    [pscustomobject]@{ Name = $Name; Message = $message; Ran = [System.IO.Directory]::GetFiles($folder, '*.ran').Length }
}

$ok = [System.IO.Path]::Combine($Work, 'ok.py')
$good = [System.IO.Path]::Combine($Work, 'good', 'launcher.exe')
$bad = [System.IO.Path]::Combine($Work, 'bad', 'launcher.exe')
$mixedPath = "$([System.IO.Path]::Combine($Work, 'mixed'));$env:SystemRoot\System32"
$nonePath = "$([System.IO.Path]::Combine($Work, 'none'));$env:SystemRoot\System32"

Invoke-Case 'R1' @{ PythonExecutable = $Python; ScriptPath = $ok }
Invoke-Case 'R2' @{ PythonExecutable = $Python; ScriptPath = [System.IO.Path]::Combine($Work, 'exit2.py') }
Invoke-Case 'R3' @{ PythonExecutable = $Python; ScriptPath = [System.IO.Path]::Combine($Work, 'exit1.py') }
Invoke-Case 'R4Stop' @{ PythonExecutable = $good; ScriptPath = $ok; ErrorAction = 'Stop' } 'good'
Invoke-Case 'R4Ignore' @{ PythonExecutable = $good; ScriptPath = $ok; ErrorAction = 'Ignore' } 'good'
Invoke-Case 'R5' @{ PythonExecutable = $good; ScriptPath = $ok } 'good'
Invoke-Case 'R6Stop' @{ PythonExecutable = $bad; ScriptPath = $ok; ErrorAction = 'Stop' } 'bad'
Invoke-Case 'R6Default' @{ PythonExecutable = $bad; ScriptPath = $ok } 'bad'
Invoke-SilencedCase 'R10Good' 'good' 'SilentlyContinue'
Invoke-SilencedCase 'R10Silent' 'bad' 'SilentlyContinue'
Invoke-SilencedCase 'R10Ignore' 'bad' 'Ignore'

$env:PATH = $mixedPath
Invoke-Case 'R7' @{ ScriptPath = $ok; ErrorAction = 'Stop' } 'mixed'
$env:PATH = $nonePath
Invoke-Case 'R8' @{ ScriptPath = $ok; ErrorAction = 'Stop' } 'none'
$env:PATH = $startPath

# Last, because it replaces a module function: the first helper called after the probes records
# the preference it sees.
& (Get-Module AzureArcFramework) {
    function script:Test-ModelDirectoryTrust {
        param([string]$Path)
        $global:SeenPreference = [string]$ErrorActionPreference
        [pscustomobject]@{ Status = 'NotChecked'; Path = $Path; Reason = '' }
    }
}
Invoke-Case 'R9Stop' @{ PythonExecutable = $Python; ScriptPath = $ok; ErrorAction = 'Stop' }
Invoke-Case 'R9Silent' @{ PythonExecutable = $Python; ScriptPath = $ok; ErrorAction = 'SilentlyContinue' }
$env:PATH = $mixedPath
Invoke-Case 'R9Fallback' @{ ScriptPath = $ok; ErrorAction = 'SilentlyContinue' }
$env:PATH = $startPath
'@
        $scenarioPath = [System.IO.Path]::Combine($script:Work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $both = Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $script:Work -TimeoutSeconds 300 -Argument @{
            Module = $module; Work = $script:Work; Models = $models; Python = $python[0].Source
        }
        foreach ($run in $both) { $script:Runs[$run.Shell] = $run }

        # Fails the row unless the child reported the shell the row names.
        function Get-Case {
            param([string]$Edition, [string]$Major, [string]$Name)
            $run = $script:Runs[$Edition]
            $run.Edition | Should -BeExactly $Edition
            ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
            $cases = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
            $cases[0]
        }
    }

    It 'R1 returns the engine result in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R1'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'ok'
    }

    It 'R2 names exit code 2 in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R2'
        $case.Message | Should -BeExactly 'AI Engine script failed with exit code 2 (CorrelationId: X): engine said no'
    }

    It 'R3 names exit code 1 in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R3'
        $case.Message | Should -BeExactly 'AI Engine script failed with exit code 1 (CorrelationId: X).'
    }

    It 'R4 accepts a launcher that writes its version to stderr, under Stop and Ignore, in <Edition>' -ForEach $shellCases {
        foreach ($name in 'R4Stop', 'R4Ignore') {
            $case = Get-Case $Edition $Major $name
            $case.Message | Should -BeExactly ''
            $case.Stub | Should -BeExactly 'launcher.exe'
            $case.Ran | Should -Be 1
        }
    }

    It 'R5 accepts a launcher that writes its version to stderr, by default, in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R5'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'launcher.exe'
        $case.Ran | Should -Be 1
    }

    It 'R6 refuses a launcher that exits 9009 and does not start the engine in <Edition>' -ForEach $shellCases {
        foreach ($name in 'R6Stop', 'R6Default') {
            $case = Get-Case $Edition $Major $name
            $case.Message | Should -BeExactly 'Python executable not found.'
            $case.Ran | Should -Be 0
        }
    }

    It 'R7 falls back to python3 that writes its version to stderr, under Stop, in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R7'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'python3.exe'
        $case.Ran | Should -Be 1
    }

    It 'R8 refuses when python and python3 both exit 9009 in <Edition>' -ForEach $shellCases {
        $case = Get-Case $Edition $Major 'R8'
        $case.Message | Should -BeExactly 'Python executable not found.'
        $case.Ran | Should -Be 0
    }

    It 'R9 gives the caller preference back after the probes in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'R9Stop').Seen | Should -BeExactly 'Stop'
        (Get-Case $Edition $Major 'R9Silent').Seen | Should -BeExactly 'SilentlyContinue'
        (Get-Case $Edition $Major 'R9Fallback').Seen | Should -BeExactly 'SilentlyContinue'
    }

    It 'R10 does not start a refused Python when the caller silences errors, in <Edition>' -ForEach $shellCases {
        (Get-Case $Edition $Major 'R10Good').Ran | Should -Be 1
        (Get-Case $Edition $Major 'R10Silent').Ran | Should -Be 0
        (Get-Case $Edition $Major 'R10Ignore').Ran | Should -Be 0
    }

    It 'H1 gives a 5.1 child only the three Windows PowerShell module folders' {
        $path = [System.IO.Path]::Combine($script:Work, 'modulepath.ps1')
        [System.IO.File]::WriteAllText($path, '$env:PSModulePath -split '';''')
        $run = Invoke-InBothShells -ScriptPath $path -WorkingDirectory $script:Work -Shell Desktop
        $expected = @(
            [System.IO.Path]::Combine([System.Environment]::GetFolderPath('MyDocuments'), 'WindowsPowerShell\Modules')
            [System.IO.Path]::Combine($env:ProgramFiles, 'WindowsPowerShell\Modules')
            [System.IO.Path]::Combine($env:windir, 'system32\WindowsPowerShell\v1.0\Modules')
        )
        $run.Edition | Should -BeExactly 'Desktop'
        (@($run.Result) | Microsoft.PowerShell.Utility\Sort-Object) -join ';' |
            Should -Be (($expected | Microsoft.PowerShell.Utility\Sort-Object) -join ';')
    }

    It 'H2 stops a child that runs too long, and what it started' {
        $path = [System.IO.Path]::Combine($script:Work, 'sleeper.ps1')
        $pidFile = [System.IO.Path]::Combine($script:Work, 'sleeper.pids')
        [System.IO.File]::WriteAllText($path, @'
param([string]$PidFile)
$shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$second = Start-Process -FilePath $shell -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 60' -NoNewWindow -PassThru
[System.IO.File]::WriteAllLines($PidFile, [string[]]@($PID, $second.Id))
Start-Sleep -Seconds 60
'@)
        $ids = @()
        try {
            $run = Invoke-InBothShells -ScriptPath $path -WorkingDirectory $script:Work -Argument @{ PidFile = $pidFile } -TimeoutSeconds 15 -Shell Desktop
            if ([System.IO.File]::Exists($pidFile)) { $ids = @([System.IO.File]::ReadAllLines($pidFile) | Microsoft.PowerShell.Core\ForEach-Object { [int]$_ }) }

            $run.TimedOut | Should -BeExactly $true
            ($null -eq $run.Result) | Should -BeExactly $true
            $ids.Count | Should -Be 2
            $deadline = [datetime]::UtcNow.AddSeconds(10)
            do {
                $alive = @($ids | Microsoft.PowerShell.Core\Where-Object { Microsoft.PowerShell.Management\Get-Process -Id $_ -ErrorAction SilentlyContinue })
                if ($alive.Count -eq 0) { break }
                Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 200
            } while ([datetime]::UtcNow -lt $deadline)
            $alive.Count | Should -Be 0
        }
        finally {
            foreach ($id in $ids) {
                # Only a PowerShell process: an id can be reused once its process has ended.
                Microsoft.PowerShell.Management\Get-Process -Id $id -ErrorAction SilentlyContinue |
                    Microsoft.PowerShell.Core\Where-Object { $_.ProcessName -eq 'powershell' } |
                    Microsoft.PowerShell.Management\Stop-Process -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'H3 reports a script that throws, and a result that cannot be saved' {
        $path = [System.IO.Path]::Combine($script:Work, 'throws.ps1')
        [System.IO.File]::WriteAllText($path, '[Console]::Out.WriteLine(''to stdout''); [Console]::Error.WriteLine(''to stderr''); ''lost''; throw ''on purpose''')
        $runs = @(Invoke-InBothShells -ScriptPath $path -WorkingDirectory $script:Work)
        $runs.Count | Should -Be 2
        foreach ($run in $runs) {
            $run.ExitCode | Should -Be 1
            $run.Error | Should -BeExactly 'on purpose'
            @($run.Result).Count | Should -Be 0
            $run.StdOut.Trim() | Should -BeExactly 'to stdout'
            $run.StdErr.Trim() | Should -BeExactly 'to stderr'
        }

        # 5.1 cannot write a dictionary whose key is a number as JSON.
        [System.IO.File]::WriteAllText($path, '@{ 1 = ''a'' }')
        $run = Invoke-InBothShells -ScriptPath $path -WorkingDirectory $script:Work -Shell Desktop
        $run.ExitCode | Should -Be 1
        [string]::IsNullOrEmpty($run.Error) | Should -BeExactly $false
        @($run.Result).Count | Should -Be 0
    }
}

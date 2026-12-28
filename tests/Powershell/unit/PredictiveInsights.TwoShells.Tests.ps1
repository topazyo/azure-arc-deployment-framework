# tests/Powershell/unit/PredictiveInsights.TwoShells.Tests.ps1
#
# Get-PredictiveInsights in Windows PowerShell 5.1 and in PowerShell 7, one child
# process per shell, with the module imported. R rows: the engine's exit code and
# the Python probes. H rows: the two-shell helper itself. L rows: how the engine is started.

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

# How Get-PredictiveInsights starts the engine, waits for it and reads its output. The engine is a
# compiled stand-in that acts as the name of the engine script says.
Describe 'Get-PredictiveInsights starts the engine in both shells' {
    BeforeAll {
        $support = [System.IO.Path]::Combine($PSScriptRoot, '..', '_support')
        . ([System.IO.Path]::Combine($support, 'Invoke-InBothShells.ps1'))
        . ([System.IO.Path]::Combine($support, 'New-TrustedModelDirectory.ps1'))
        $module = [System.IO.Path]::GetFullPath(
            [System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell', 'AzureArcFramework.psd1'))
        $script:Work = [System.IO.Path]::Combine([string]$TestDrive, 'launch')
        $null = [System.IO.Directory]::CreateDirectory($script:Work)
        $models = New-TrustedModelDirectory -Container ([System.IO.Path]::Combine($script:Work, 'trusted'))

        # exit0, exit1 and exit2 end at once and leave a marker file. hold and leave start a second
        # process that keeps the output streams open for a minute; hold then stays as well, leave ends.
        # late ends at once and its second process writes the result. big writes 400 kB to each
        # stream in turns, and gives up after 20 seconds when nobody reads them.
        $compile = @'
param([string]$Target)
$ErrorActionPreference = 'Stop'
Add-Type -OutputType ConsoleApplication -OutputAssembly $Target -TypeDefinition @"
using System; using System.Diagnostics; using System.IO; using System.Reflection; using System.Text; using System.Threading;
public static class Engine {
    static string self = Assembly.GetExecutingAssembly().Location;
    static void Out(string text) { Write(Console.OpenStandardOutput(), text); }
    static void Err(string text) { Write(Console.OpenStandardError(), text); }
    static void Write(Stream stream, string text) { byte[] b = new UTF8Encoding(false).GetBytes(text); stream.Write(b, 0, b.Length); stream.Flush(); }
    static void Second(string mode) {
        ProcessStartInfo start = new ProcessStartInfo(self, mode); start.UseShellExecute = false;
        Process second = Process.Start(start);
        File.WriteAllText(self + ".pids", Process.GetCurrentProcess().Id + "\n" + second.Id);
    }
    static void GiveUp() { Thread.Sleep(20000); Environment.Exit(3); }
    public static int Main(string[] a) {
        string result = "{\"stub\":\"ok\"}";
        switch (Path.GetFileNameWithoutExtension(a[0])) {
            case "--version": return 0;
            case "second-hold": Thread.Sleep(60000); return 0;
            case "second-late": Thread.Sleep(700); Out(result); return 0;
            case "hold": Second("second-hold"); Out(result); Thread.Sleep(60000); return 0;
            case "leave": Second("second-hold"); Out(result); return 0;
            case "late": Second("second-late"); return 0;
            case "accent": Err("caf\u00e9 \u20ac\n"); return 2;
            case "where": Out("{\"stub\":\"" + File.Exists(a[0]) + " " + File.ReadAllText(a[Array.IndexOf(a, "--configpath") + 1]) + "\"}"); return 0;
            case "big":
                Thread giveUp = new Thread(GiveUp); giveUp.IsBackground = true; giveUp.Start();
                string half = new string('x', 200000);
                Err(half); Out("{\"stub\":\"" + half); Err(half); Out(half + "\"}"); return 0;
        }
        string name = Path.GetFileNameWithoutExtension(a[0]);
        Out(result);
        File.WriteAllText(self + ".ended", "");
        return int.Parse(name.Substring(4));
    }
}
"@
'@
        $engine = [System.IO.Path]::Combine($script:Work, 'engine.exe')
        $compilePath = [System.IO.Path]::Combine($script:Work, 'compile.ps1')
        [System.IO.File]::WriteAllText($compilePath, $compile)
        $compiled = Invoke-InBothShells -ScriptPath $compilePath -WorkingDirectory $script:Work -Argument @{ Target = $engine } -Shell Desktop
        if (-not [System.IO.File]::Exists($engine)) {
            throw "The engine stand-in was not compiled (TimedOut=$($compiled.TimedOut) ExitCode=$($compiled.ExitCode)): $($compiled.Error)"
        }
        foreach ($name in 'exit0', 'exit1', 'exit2', 'hold', 'leave', 'late', 'accent', 'big') {
            [System.IO.File]::WriteAllText([System.IO.Path]::Combine($script:Work, "$name.py"), '')
        }
        # Only in this folder, which is not the one the child process starts in.
        $elsewhere = [System.IO.Path]::Combine($script:Work, 'elsewhere')
        $null = [System.IO.Directory]::CreateDirectory($elsewhere)
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($elsewhere, 'where.py'), '')
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($elsewhere, 'config.json'), 'config read')

        $scenarios = @'
param([string]$Module, [string]$Work, [string]$Models)
# Each shell has its own launcher, for its marker files, and its own folder for the output files.
$own = [System.IO.Path]::Combine($Work, $PSVersionTable.PSEdition)
$null = [System.IO.Directory]::CreateDirectory($own)
$launcher = [System.IO.Path]::Combine($own, 'engine.exe')
[System.IO.File]::Copy([System.IO.Path]::Combine($Work, 'engine.exe'), $launcher)
$env:TMP = $env:TEMP = $own
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($own, 'framework.log')
Import-Module $Module -Force -WarningAction SilentlyContinue
$global:Delays = 0

function Invoke-Launch {
    param([string]$Name, [string]$Script, [hashtable]$With = @{})
    $stub = ''
    $message = ''
    $alive = $false
    $lines = @()
    $second = $false
    [System.IO.File]::Delete("$launcher.ended")
    [System.IO.File]::Delete("$launcher.pids")
    $global:Delays = 0
    $call = @{ ServerName = 'SRV'; AIModelDirectory = $Models; MaxRetries = 0; TimeoutSeconds = 60; CorrelationId = $Name
        PythonExecutable = $launcher; ScriptPath = [System.IO.Path]::Combine($Work, "$Script.py") }
    foreach ($key in $With.Keys) { $call[$key] = $With[$key] }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        try {
            $output = @(Get-PredictiveInsights @call 2>$null 3>$null 4>&1)
            $lines = @($output | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message })
            $stub = [string]($output | Where-Object { $_ -isnot [System.Management.Automation.VerboseRecord] }).stub
        }
        catch { $message = $_.Exception.Message }
        $seconds = $watch.Elapsed.TotalSeconds
    }
    finally {
        $second = [System.IO.File]::Exists("$launcher.pids")
        if ($second) {
            $ids = [int[]][System.IO.File]::ReadAllLines("$launcher.pids")
            # Only this launcher: an id can be reused once its process has ended.
            $left = @(Get-Process -Id $ids -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'engine' })
            $alive = $left.Id -contains $ids[0]
            $left | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
    [pscustomobject]@{
        Name = $Name; Stub = $stub; Message = $message; Seconds = $seconds; Alive = $alive; Second = $second; Delays = $global:Delays
        NotRead = @($lines -like '*output not read to its end*').Count
        Ran = [System.IO.File]::Exists("$launcher.ended"); Files = [System.IO.Directory]::GetFiles($own, "arc_std*_${Name}_*").Length
    }
}

Invoke-Launch 'L4' 'hold' @{ TimeoutSeconds = 10 }
Invoke-Launch 'L12' 'exit0' @{ CorrelationId = 'L4' }
Invoke-Launch 'L5' 'leave' @{ Verbose = $true }
Invoke-Launch 'L6' 'late'
$big = Invoke-Launch 'L7' 'big'
$big.Stub = "$($big.Stub.Length) characters"
$big
Invoke-Launch 'L8' 'accent'
# What the command reads when the file holds the same bytes.
$sample = [System.IO.Path]::Combine($own, 'sample.txt')
[System.IO.File]::WriteAllText($sample, "caf$([char]0xe9) $([char]0x20ac)", (New-Object System.Text.UTF8Encoding($false)))
[pscustomobject]@{ Name = 'L8Expected'; Text = "$(Get-Content -Path $sample -Raw)" }

Push-Location -LiteralPath ([System.IO.Path]::Combine($Work, 'elsewhere'))
Invoke-Launch 'L3' '' @{ ScriptPath = '.\where.py'; AIConfigPath = '.\config.json' }
Pop-Location

$global:WhatIfPreference = $true
Invoke-Launch 'L9' 'exit0'
$global:WhatIfPreference = $false
# Asks before the start. This shell is not interactive, so the question is an error.
$global:ConfirmPreference = 'Low'
Invoke-Launch 'L11' 'exit0'
$global:ConfirmPreference = 'High'

# A launch that fails: both files exist by then, and must not stay open.
$out = [System.IO.Path]::Combine($own, 'failed.out')
$err = [System.IO.Path]::Combine($own, 'failed.err')
$launch = & (Get-Module AzureArcFramework) {
    param($Out, $Err)
    try { $null = Start-PredictiveInsightsProcess -FilePath "$Out.missing.exe" -ArgumentList 'x' -RedirectStandardOutput $Out -RedirectStandardError $Err; 'started' }
    catch { 'threw' }
} $out $err
$state = foreach ($file in $out, $err) {
    if (-not [System.IO.File]::Exists($file)) { 'missing' } else { try { [System.IO.File]::Delete($file); 'closed' } catch { 'open' } }
}
[pscustomobject]@{ Name = 'L10'; Outcome = "$launch, $($state -join ', ')" }

# Last, because it replaces module functions. The engine has ended when the start of the engine
# returns: whichever command starts it is wrapped, and the process it returns is not touched.
& (Get-Module AzureArcFramework) {
    param($Ended)
    $script:Ended = $Ended
    $script:RealStart = $null
    function script:Wait-EngineEnd {
        $limit = [datetime]::UtcNow.AddSeconds(30)
        while (-not [System.IO.File]::Exists($script:Ended)) {
            if ([datetime]::UtcNow -gt $limit) { throw 'the engine did not end' }
            Start-Sleep -Milliseconds 50
        }
        Start-Sleep -Milliseconds 1500
        $global:Delays++
    }
    function script:Start-Process {
        [CmdletBinding()]
        param($FilePath, $ArgumentList, [switch]$NoNewWindow, [switch]$PassThru, $RedirectStandardOutput, $RedirectStandardError)
        Microsoft.PowerShell.Management\Start-Process @PSBoundParameters
        Wait-EngineEnd
    }
    if (Get-Command -Name Start-PredictiveInsightsProcess -ErrorAction SilentlyContinue) {
        $script:RealStart = (Get-Command -Name Start-PredictiveInsightsProcess).ScriptBlock
        function script:Start-PredictiveInsightsProcess {
            [CmdletBinding()]
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
            & $script:RealStart @PSBoundParameters
            Wait-EngineEnd
        }
    }
} "$launcher.ended"
Invoke-Launch 'L1' 'exit0'
Invoke-Launch 'L2One' 'exit1'
Invoke-Launch 'L2Two' 'exit2'
& (Get-Module AzureArcFramework) {
    if (-not $script:RealStart) { return }
    function script:Start-PredictiveInsightsProcess {
        [CmdletBinding()]
        param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError)
        $process = & $script:RealStart @PSBoundParameters
        Wait-EngineEnd
        $failed = New-Object -TypeName 'System.Threading.Tasks.TaskCompletionSource[object]'
        $failed.SetException((New-Object -TypeName System.IO.IOException -ArgumentList 'the copy failed'))
        $process.OutputCopy = $failed.Task
        $process
    }
}
Invoke-Launch 'L13' 'exit0'
'@
        $scenarioPath = [System.IO.Path]::Combine($script:Work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $both = Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $script:Work -TimeoutSeconds 300 -Argument @{
            Module = $module; Work = $script:Work; Models = $models
        }
        foreach ($run in $both) { $script:Runs[$run.Shell] = $run }

        # Fails the row unless the child reported the shell the row names.
        function Get-Launch {
            param([string]$Edition, [string]$Major, [string]$Name)
            $run = $script:Runs[$Edition]
            $run.Edition | Should -BeExactly $Edition
            ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
            $cases = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
            $cases[0]
        }
    }

    It 'L1 returns the result of an engine that has already ended in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L1'
        $case.Delays | Should -BeGreaterThan 0
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'ok'
    }

    It 'L2 names the exit code of an engine that has already ended in <Edition>' -ForEach $shellCases {
        foreach ($code in @{ Name = 'L2One'; Text = '1' }, @{ Name = 'L2Two'; Text = '2' }) {
            $case = Get-Launch $Edition $Major $code.Name
            $case.Delays | Should -BeGreaterThan 0
            $case.Message | Should -BeExactly "AI Engine script failed with exit code $($code.Text) (CorrelationId: $($code.Name))."
        }
    }

    It 'L3 finds a relative script and config after Set-Location in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L3'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'True config read'
    }

    It 'L4 stops an engine at the time limit while another process holds its output, in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L4'
        $case.Message | Should -BeExactly 'AI Engine timed out after 10 seconds (CorrelationId: L4).'
        $case.Second | Should -BeExactly $true
        $case.Seconds | Should -BeLessThan 40
        $case.Alive | Should -BeExactly $false
        $case.Files | Should -Be 0
    }

    It 'L5 returns the result of an engine that ended while another process holds its output, in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L5'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'ok'
        $case.Second | Should -BeExactly $true
        $case.Seconds | Should -BeLessThan 40
        $case.Files | Should -Be 0
        $case.NotRead | Should -Be 1
    }

    It 'L6 reads output that arrives just after the engine ended in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L6'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'ok'
    }

    It 'L7 reads both streams at the same time in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L7'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly '400000 characters'
    }

    It 'L8 keeps the bytes of an error line that is not ASCII in <Edition>' -ForEach $shellCases {
        $expected = (Get-Launch $Edition $Major 'L8Expected').Text
        $case = Get-Launch $Edition $Major 'L8'
        $case.Message | Should -BeExactly "AI Engine script failed with exit code 2 (CorrelationId: L8): $expected"
    }

    It 'L9 does not start the engine when the session previews changes in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L9'
        $case.Ran | Should -BeExactly $false
        $case.Message | Should -BeLike '*null-valued expression*'
    }

    It 'L10 closes both files when the engine cannot be started in <Edition>' -ForEach $shellCases {
        (Get-Launch $Edition $Major 'L10').Outcome | Should -BeExactly 'threw, closed, closed'
    }

    It 'L11 does not start the engine when the session asks for confirmation and nobody can answer, in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L11'
        $case.Ran | Should -BeExactly $false
        $case.Message | Should -BeLike '*NonInteractive mode*'
    }

    It 'L12 runs again with the correlation ID of a call that was stopped, in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L12'
        $case.Message | Should -BeExactly ''
        $case.Stub | Should -BeExactly 'ok'
    }

    It 'L13 reports output that could not be copied in <Edition>' -ForEach $shellCases {
        $case = Get-Launch $Edition $Major 'L13'
        $case.Delays | Should -Be 1
        $case.Message | Should -BeExactly 'the copy failed'
    }
}

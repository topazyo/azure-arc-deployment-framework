# tests/Powershell/unit/SilencedRefusals.TwoShells.Tests.ps1
#
# A command that refuses its input, or that fails, must stop there, also when the caller
# silences errors. Checked in Windows PowerShell 5.1 and in PowerShell 7, one child process per
# shell, with the module imported.
#   E rows: Get-PredictiveInsights. D rows: Initialize-ArcDeployment. A rows: Invoke-ArcAnalysis.
#
# Each case runs with five error settings: none, -ErrorAction Stop, SilentlyContinue and Ignore,
# and $ErrorActionPreference = 'SilentlyContinue'. Loud is what the first two must do, Quiet
# what the other three must do. Nothing here contacts Azure: every Azure command is a stand-in.

BeforeDiscovery {
    $cases = @(
        @{ Id = 'E1'; Title = 'starts the engine and returns one result'; Loud = 'probe 1, run 1, returned 1'; Quiet = 'probe 1, run 1, returned 1' }
        @{ Id = 'E2'; Title = 'accepts flat server data'; Loud = 'probe 1, run 1, returned 1'; Quiet = 'probe 1, run 1, returned 1' }
        @{ Id = 'E3'; Title = 'stops at a refused model folder'; Quiet = 'probe 1, run 0, returned 0'
            Loud = "probe 1, run 0, threw AI model directory refused: AI model directory '\\server\share\models' is not a plain local path; pass a full path such as C:\Program Files\AzureArcFramework\models." }
        @{ Id = 'E4'; Title = 'stops at a server data key that is not a string'; Quiet = 'probe 1, run 0, returned 0'
            Loud = "probe 1, run 0, threw ServerData has a key of type 'System.Int32'; every key must be a string." }
        @{ Id = 'E5'; Title = 'stops at server data of another server'; Quiet = 'probe 1, run 0, returned 0'
            Loud = "probe 1, run 0, threw ServerData key 'server_name_id' does not match -ServerName; omit it or pass the same server name." }
        @{ Id = 'E6'; Title = 'stops at a server data value that is NaN'; Quiet = 'probe 1, run 0, returned 0'
            Loud = "probe 1, run 0, threw ServerData key 'cpu_usage' is NaN or infinite; send a finite number." }
        @{ Id = 'E7'; Title = 'stops at a server data value that is an object'; Quiet = 'probe 1, run 0, returned 0'
            Loud = "probe 1, run 0, threw ServerData key 'nested' holds a System.Collections.Hashtable; only strings, numbers, booleans, dates and `$null are sent." }
        @{ Id = 'E8'; Title = 'stops at server data that is too long'; Quiet = 'probe 1, run 0, returned 0'
            Loud = 'probe 1, run 0, threw ServerData serializes to 9034 characters; the limit is 8192.' }
        @{ Id = 'E9'; Title = 'stops at a NUL character in an argument'; Quiet = 'probe 1, run 0, returned 0'
            Loud = 'probe 1, run 0, threw Native argument 2 contains a NUL character, which would end the command line early.' }
        @{ Id = 'E10'; Title = 'stops when the file in -ScriptPath is missing'; Quiet = 'probe 0, run 0, returned 0'
            Loud = 'probe 0, run 0, threw AI Engine script not found.' }
        @{ Id = 'E11'; Title = 'stops when the default engine script is missing'; Quiet = 'probe 0, run 0, returned 0'
            Loud = 'probe 0, run 0, threw AI Engine script not found.' }
        @{ Id = 'E12'; Title = 'returns nothing after exit code 1'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw AI Engine script failed with exit code 1 (CorrelationId: quiet).' }
        @{ Id = 'E13'; Title = 'returns nothing after empty output'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw AI Engine returned empty output.' }
        @{ Id = 'E14'; Title = 'returns nothing after output that is not JSON'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw JSON parsing failed.' }
        @{ Id = 'E15'; Title = 'returns nothing after a run stopped at the time limit'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw AI Engine timed out after 10 seconds (CorrelationId: quiet).' }
        @{ Id = 'E16'; Title = 'returns nothing after a run that ends just past the time limit'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw AI Engine timed out after 10 seconds (CorrelationId: quiet).' }
        @{ Id = 'E17'; Title = 'does not retry a failed launch'; Quiet = 'probe 1, run 1, returned 0'
            Loud = 'probe 1, run 1, threw cannot start' }
        @{ Id = 'E18'; Title = 'stops when the retry after a timeout does not launch'; Quiet = 'probe 1, run 2, returned 0'
            Loud = 'probe 1, run 2, threw cannot start' }
        @{ Id = 'E19'; Title = 'does not go on with python3 when python is refused'; Quiet = 'probe 0, run 0, returned 0'
            Loud = "probe 0, run 0, threw Python executable 'python.bat' is a batch file; cmd.exe does not honour the argument quoting, so pass the path of python.exe." }

        @{ Id = 'D1'; Title = 'creates the group in the target subscription'; Loud = 'CREATE-TARGET, returned 1'; Quiet = 'CREATE-TARGET, returned 1' }
        @{ Id = 'D2'; Title = 'tags an existing group in the target subscription'; Loud = 'TAG-TARGET, returned 1'; Quiet = 'TAG-TARGET, returned 1' }
        @{ Id = 'D3'; Title = 'switches to the target subscription first'; Loud = 'SETCONTEXT CREATE-TARGET, returned 1'; Quiet = 'SETCONTEXT CREATE-TARGET, returned 1' }
        @{ Id = 'D4'; Title = 'creates no group when the switch fails'; Loud = 'SETCONTEXT, threw Failed to set Azure context.'; Quiet = 'SETCONTEXT, returned 0' }
        @{ Id = 'D5'; Title = 'tags no group when the switch fails'; Loud = 'SETCONTEXT, threw Failed to set Azure context.'; Quiet = 'SETCONTEXT, returned 0' }
        @{ Id = 'D6'; Title = 'stops without a login'; Loud = 'no call, threw Azure login required.'; Quiet = 'no call, returned 0' }
        @{ Id = 'D7'; Title = 'stops without Az.Accounts'; Loud = 'no call, threw Az.Accounts module not found.'; Quiet = 'no call, returned 0' }
        @{ Id = 'D8'; Title = 'does not switch the subscription without Az.Accounts'; Loud = 'no call, threw Az.Accounts module not found.'; Quiet = 'no call, returned 0' }
        @{ Id = 'D9'; Title = 'stops without Az.Resources'; Loud = 'no call, threw Az.Resources module not found.'; Quiet = 'no call, returned 0' }
        @{ Id = 'D10'; Title = 'does not switch the subscription without Az.Resources'; Loud = 'no call, threw Az.Resources module not found.'; Quiet = 'no call, returned 0' }
        @{ Id = 'D11'; Title = 'returns nothing when the group cannot be created'; Loud = 'CREATE-TARGET, threw Resource group creation failed.'; Quiet = 'CREATE-TARGET, returned 0' }
        @{ Id = 'D12'; Title = 'creates no group for a login without a subscription'; Loud = 'no call, returned 0'; Quiet = 'no call, returned 0' }

        @{ Id = 'A1'; Title = 'analyzes a dictionary'; Loud = 'no call, returned 1'; Quiet = 'no call, returned 1' }
        @{ Id = 'A2'; Title = 'returns nothing for an array'; Quiet = 'no call, returned 0'
            Loud = 'no call, threw DiagnosticData must be a hashtable, an ordered dictionary or a PSCustomObject such as Start-ArcDiagnostics returns.' }
        @{ Id = 'A3'; Title = 'returns nothing for a string'; Quiet = 'no call, returned 0'
            Loud = 'no call, threw DiagnosticData must be a hashtable, an ordered dictionary or a PSCustomObject such as Start-ArcDiagnostics returns.' }
    )
    $rows = foreach ($case in $cases) {
        foreach ($shell in @(@{ Edition = 'Desktop'; Major = '5' }, @{ Edition = 'Core'; Major = '7' })) { $case + $shell }
    }
}

Describe 'Refusals when the caller silences errors' {
    BeforeAll {
        $support = [System.IO.Path]::Combine($PSScriptRoot, '..', '_support')
        . ([System.IO.Path]::Combine($support, 'Invoke-InBothShells.ps1'))
        . ([System.IO.Path]::Combine($support, 'New-TrustedModelDirectory.ps1'))
        $module = [System.IO.Path]::GetFullPath(
            [System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell', 'AzureArcFramework.psd1'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'silenced')
        $null = [System.IO.Directory]::CreateDirectory($work)
        $models = New-TrustedModelDirectory -Container ([System.IO.Path]::Combine($work, 'trusted'))

        # Stands in for python.exe. It notes each start in launcher.log, a --version probe or a run,
        # so a row can tell whether anything started. A run then acts as the name of the engine
        # script says. It stays for half a second, because 5.1 loses the exit code of a process that ends
        # before its handle is opened. Only 5.1's Add-Type can write an .exe.
        $compile = @'
param([string]$Target)
$ErrorActionPreference = 'Stop'
Add-Type -OutputType ConsoleApplication -OutputAssembly $Target -TypeDefinition @"
using System; using System.IO; using System.Reflection;
public static class Launcher {
    public static int Main(string[] a) {
        string log = Path.Combine(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location), "launcher.log");
        bool probe = a.Length > 0 && a[0] == "--version";
        File.AppendAllText(log, probe ? "probe\n" : "run\n");
        if (probe) return 0;
        System.Threading.Thread.Sleep(500);
        string script = Path.GetFileName(a[0]);
        if (script == "empty.py") return 0;
        Console.Out.Write(script == "notjson.py" ? "not JSON" : "{\"stub\":\"ok\"}");
        return script == "exit1.py" ? 1 : 0;
    }
}
"@
'@
        $launcher = [System.IO.Path]::Combine($work, 'launcher.exe')
        $compilePath = [System.IO.Path]::Combine($work, 'compile.ps1')
        [System.IO.File]::WriteAllText($compilePath, $compile)
        $compiled = Invoke-InBothShells -ScriptPath $compilePath -WorkingDirectory $work -Argument @{ Target = $launcher } -Shell Desktop
        if (-not [System.IO.File]::Exists($launcher)) {
            throw "The launcher was not compiled (TimedOut=$($compiled.TimedOut) ExitCode=$($compiled.ExitCode)): $($compiled.Error)"
        }
        # For E19: PATH finds python as a batch file, which is refused, and a python3 that works.
        [System.IO.File]::Copy($launcher, [System.IO.Path]::Combine($work, 'python3.exe'))
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($work, 'python.bat'), '@echo run>>"%~dp0launcher.log"')
        foreach ($name in 'ok.py', 'exit1.py', 'empty.py', 'notjson.py') { [System.IO.File]::WriteAllText([System.IO.Path]::Combine($work, $name), '') }

        # Both scenario scripts start with this. A child script runs under the helper's try, and a
        # try around the call hides what is tested, so each call is a pipeline of its own.
        $common = @'
param([string]$Module, [string]$Work, [string]$Models)
$space = [runspacefactory]::CreateRunspace()
$space.Open()
function Invoke-InSpace {
    param([string]$Script, [object[]]$With)
    $shell = [powershell]::Create()
    try {
        $shell.Runspace = $space
        $null = $shell.AddScript($Script)
        foreach ($value in $With) { $null = $shell.AddArgument($value) }
        , @($shell.Invoke())
    }
    finally { $shell.Dispose() }
}
$null = Invoke-InSpace 'param($Module, $Log)
    $global:AzureArcFramework_LogPath = $Log
    Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility, Microsoft.PowerShell.Security
    Import-Module $Module -WarningAction SilentlyContinue' $Module, ([System.IO.Path]::Combine($Work, 'framework.log'))
function Invoke-Case {
    param([string]$Id, [string]$Command, [hashtable]$Call, [hashtable]$State = @{})
    $outcomes = foreach ($setting in 'none', 'Stop', 'SilentlyContinue', 'Ignore', 'variable') {
        Reset-Call
        $end = try {
            $output = Invoke-InSpace ('param($Call, $State, $Setting)
                $Call = $Call.Clone()
                if ($Setting -in ''Stop'', ''SilentlyContinue'', ''Ignore'') { $Call.ErrorAction = $Setting }
                $global:State = $State
                $global:Calls = @()
                Set-CaseState
                $global:ErrorActionPreference = if ($Setting -eq ''variable'') { ''SilentlyContinue'' } else { ''Continue'' }
                ' + $Command + ' @Call 2>$null 3>$null') $Call, $State, $setting
            "returned $($output.Count)"
        }
        catch { 'threw ' + ($_.Exception.InnerException.Message.Replace("$Work\", '') -replace '\s*\(?Parameter( name:)? ''?DiagnosticData.*$') }
        "${setting}: $(Read-Call), $end"
    }
    [pscustomobject]@{ Id = $Id; Outcomes = $outcomes -join [char]10 }
}
'@
        $engine = $common + @'

# The command names its output files after the correlation ID, so two runs must not share a folder.
$env:TMP = $env:TEMP = $env:PATH = $Work
$log = [System.IO.Path]::Combine($Work, 'launcher.log')
function Reset-Call { [System.IO.File]::WriteAllText($log, '') }
function Read-Call {
    $lines = [System.IO.File]::ReadAllLines($log)
    "probe $(@($lines -eq 'probe').Count), run $(@($lines -eq 'run').Count)"
}
# With State.Launch, Start-Process is a stand-in: no process starts, and the time limit passes at once.
$null = Invoke-InSpace 'param($Log)
    $global:LauncherLog = $Log
    function global:Set-CaseState {
        $root = $global:State.PythonRoot
        if ($root) { & (Get-Module AzureArcFramework) { param($Root) $script:PythonRoot = $Root } $root }
        if (-not $global:State.Launch) { return }
        function global:Start-Sleep { }
        function global:Start-Process {
            [CmdletBinding()]
            param($FilePath, $ArgumentList, [switch]$NoNewWindow, [switch]$PassThru, $RedirectStandardOutput, $RedirectStandardError)
            [System.IO.File]::AppendAllText($global:LauncherLog, "run`n")
            $global:Calls += ''run''
            if ($global:Calls.Count -ge $global:State.FailFrom) { throw ''cannot start'' }
            [System.IO.File]::WriteAllText($RedirectStandardOutput, ''{"stub":"ok"}'')
            $process = [pscustomobject]@{ ExitCode = $global:State.ExitCode }
            $process | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { $false }
            $process | Add-Member -MemberType ScriptMethod -Name Kill -Value { }
            $process
        }
    }' $log
function Invoke-EngineCase {
    param([string]$Id, [hashtable]$With = @{}, [hashtable]$State = @{}, [string]$Script = 'ok.py')
    $call = @{ ServerName = 'SRV'; AIModelDirectory = $Models; PythonExecutable = [System.IO.Path]::Combine($Work, 'launcher.exe')
        ScriptPath = [System.IO.Path]::Combine($Work, $Script); TimeoutSeconds = 60; CorrelationId = 'quiet' }
    if (-not $State.FailFrom) { $call.MaxRetries = 0 }
    if ($State.Launch) {
        $call.TimeoutSeconds = 10
        if (-not $State.FailFrom) { $State.FailFrom = 99 }
    }
    foreach ($key in $With.Keys) { $call[$key] = $With[$key] }
    Invoke-Case $Id 'Get-PredictiveInsights' $call $State
}
Invoke-EngineCase 'E1'
Invoke-EngineCase 'E2' @{ ServerData = @{ cpu_usage = 0.5; server_name_id = 'srv' } }
Invoke-EngineCase 'E3' @{ AIModelDirectory = '\\server\share\models' }
Invoke-EngineCase 'E4' @{ ServerData = @{ 1 = 'a' } }
Invoke-EngineCase 'E5' @{ ServerData = @{ server_name_id = 'OTHER' } }
Invoke-EngineCase 'E6' @{ ServerData = @{ cpu_usage = [double]::NaN } }
Invoke-EngineCase 'E7' @{ ServerData = @{ nested = @{ a = 1 } } }
Invoke-EngineCase 'E8' @{ ServerData = @{ note = 'x' * 9000 } }
Invoke-EngineCase 'E9' @{ ServerName = "SRV$([char]0)X" }
Invoke-EngineCase 'E10' -Script 'missing.py'
Invoke-EngineCase 'E11' @{ ScriptPath = '' } @{ PythonRoot = [System.IO.Path]::Combine($Work, 'missing') }
Invoke-EngineCase 'E12' -Script 'exit1.py'
Invoke-EngineCase 'E13' -Script 'empty.py'
Invoke-EngineCase 'E14' -Script 'notjson.py'
Invoke-EngineCase 'E19' @{ PythonExecutable = 'python' }
# Last, because the stand-in for Start-Process stays.
Invoke-EngineCase 'E15' -State @{ Launch = $true; ExitCode = -1 }
Invoke-EngineCase 'E16' -State @{ Launch = $true; ExitCode = 0 }
Invoke-EngineCase 'E17' -State @{ Launch = $true; ExitCode = -1; FailFrom = 1 }
Invoke-EngineCase 'E18' -State @{ Launch = $true; ExitCode = -1; FailFrom = 2 }
'@
        $azure = $common + @'

function Reset-Call { }
function Read-Call {
    $calls = @($space.SessionStateProxy.GetVariable('Calls'))
    if ($calls.Count -eq 0) { 'no call' } else { $calls -join ' ' }
}
# Stand-ins for every Azure command, and for Get-Module, with module auto-loading off. The last
# lines stop the script, before any case, when the module would reach another command.
$null = Invoke-InSpace 'param($Work)
    $global:PSModuleAutoLoadingPreference = ''None''
    function global:Set-CaseState { $global:Subscription = if ($global:State.Mismatch) { ''OTHER'' } else { ''TARGET'' }; $global:Created = [bool]$global:State.Exists }
    function global:Get-Module { param($Name, [switch]$ListAvailable) if ($Name -ne $global:State.Missing) { [pscustomobject]@{ Name = $Name } } }
    function global:Get-AzContext {
        if ($global:State.NoLogin) { return }
        $subscription = if (-not $global:State.NoSubscription) { [pscustomobject]@{ Id = $global:Subscription; Name = ''n'' } }
        [pscustomobject]@{ Account = ''a''; Subscription = $subscription; Tenant = [pscustomobject]@{ Id = ''t'' } }
    }
    function global:Set-AzContext {
        [CmdletBinding()]param($SubscriptionId, $TenantId)
        $global:Calls += ''SETCONTEXT''
        if ($global:State.SwitchFails) { throw ''no access'' }
        $global:Subscription = $SubscriptionId
    }
    function global:Get-AzResourceGroup {
        [CmdletBinding()]param($Name)
        if ($global:Created) { return [pscustomobject]@{ ResourceGroupName = $Name; Location = ''eastus''; ProvisioningState = ''Succeeded''; Tags = @{} } }
        $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new([System.Exception]::new(''not found''), ''NotFound'', ''ObjectNotFound'', $null))
    }
    function global:New-AzResourceGroup {
        [CmdletBinding()]param($Name, $Location, $Tag)
        $global:Calls += "CREATE-$global:Subscription"
        if ($global:State.CreateFails) { throw ''denied'' }
        $global:Created = $true
    }
    function global:Set-AzResourceGroup { [CmdletBinding()]param($Name, $Tag) $global:Calls += "TAG-$global:Subscription" }
    & (Microsoft.PowerShell.Core\Get-Module AzureArcFramework) {
        foreach ($name in ''Get-Module'', ''Get-AzContext'', ''Set-AzContext'', ''Get-AzResourceGroup'', ''New-AzResourceGroup'', ''Set-AzResourceGroup'') {
            $command = Get-Command -Name $name
            if ($command.CommandType -ne ''Function'' -or $command.ModuleName) { throw "No stand-in for $name" }
        }
    }' $Work
function Invoke-DeploymentCase {
    param([string]$Id, [hashtable]$State = @{})
    $call = @{ SubscriptionId = 'TARGET'; ResourceGroupName = 'rg'; Location = 'eastus'; TenantId = 't'; Tags = @{ a = 'b' }; Confirm = $false }
    Invoke-Case $Id 'Initialize-ArcDeployment' $call $State
}
Invoke-DeploymentCase 'D1'
Invoke-DeploymentCase 'D2' @{ Exists = $true }
Invoke-DeploymentCase 'D3' @{ Mismatch = $true }
Invoke-DeploymentCase 'D4' @{ Mismatch = $true; SwitchFails = $true }
Invoke-DeploymentCase 'D5' @{ Mismatch = $true; SwitchFails = $true; Exists = $true }
Invoke-DeploymentCase 'D6' @{ NoLogin = $true }
Invoke-DeploymentCase 'D7' @{ Missing = 'Az.Accounts' }
Invoke-DeploymentCase 'D8' @{ Missing = 'Az.Accounts'; Mismatch = $true }
Invoke-DeploymentCase 'D9' @{ Missing = 'Az.Resources' }
Invoke-DeploymentCase 'D10' @{ Missing = 'Az.Resources'; Mismatch = $true }
Invoke-DeploymentCase 'D11' @{ CreateFails = $true }
Invoke-DeploymentCase 'D12' @{ NoSubscription = $true }
Invoke-Case 'A1' 'Invoke-ArcAnalysis' @{ DiagnosticData = @{ ServerName = 'SRV' } }
Invoke-Case 'A2' 'Invoke-ArcAnalysis' @{ DiagnosticData = @(@{ ServerName = 'SRV' }, @{ ServerName = 'SRV' }) }
Invoke-Case 'A3' 'Invoke-ArcAnalysis' @{ DiagnosticData = 'report text' }
'@
        $script:Runs = foreach ($scenario in @{ Name = 'engine'; Text = $engine }, @{ Name = 'azure'; Text = $azure }) {
            $path = [System.IO.Path]::Combine($work, "$($scenario.Name).ps1")
            [System.IO.File]::WriteAllText($path, $scenario.Text)
            Invoke-InBothShells -ScriptPath $path -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{ Module = $module; Work = $work; Models = $models }
        }
    }

    It '<Id> <Title> in <Edition>' -ForEach $rows {
        $runs = @($script:Runs | Microsoft.PowerShell.Core\Where-Object { $_.Edition -ceq $Edition -and ([string]$_.Version -split '\.')[0] -ceq $Major })
        $runs.Count | Should -Be 2 -Because 'both scenario scripts report this shell'
        $found = @($runs | Microsoft.PowerShell.Core\ForEach-Object { $_.Result } | Microsoft.PowerShell.Core\Where-Object { $_.Id -ceq $Id })
        $found.Count | Should -Be 1 -Because "each case reports once ($(($runs | Microsoft.PowerShell.Core\ForEach-Object { "TimedOut=$($_.TimedOut) ExitCode=$($_.ExitCode) $($_.Error)" }) -join '; '))"
        $expected = "none: $Loud", "Stop: $Loud", "SilentlyContinue: $Quiet", "Ignore: $Quiet", "variable: $Quiet"
        $found[0].Outcomes | Should -BeExactly ($expected -join [char]10)
    }
}

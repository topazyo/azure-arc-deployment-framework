# tests/Powershell/unit/DefaultHosts.TwoShells.Tests.ps1
#
# The hosts that the connectivity commands test by default, the workspace ID that
# names the Log Analytics host, the DNS result, the status of the last AMA
# heartbeat, and the look-back time in its query. Each row runs in Windows
# PowerShell 5.1 and in PowerShell 7, in a child process with the module imported.
# Network and Azure commands are stubs in the child. They record each host name
# they get, and the text of the last heartbeat query.
#
# The heartbeat rows run twice. On a GitHub Actions runner the time zone is UTC+2 in the first run and
# UTC-7 in the second. No other machine's time zone is changed: there both runs use the local one.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    function Join-ShellCase { param([hashtable[]]$Case) foreach ($entry in $Case) { foreach ($shell in $shellCases) { $entry + $shell } } }
    $arc = 'agentserviceapi.guestconfiguration.azure.com gbl.his.arc.azure.com guestnotificationservice.azure.com login.microsoftonline.com management.azure.com'
    $ama = $arc -replace 'guestnotificationservice', 'global.handler.control.monitor.azure.com guestnotificationservice'
    $own = 'aBcDeF12-2222-3333-4444-555555555555.ods.opinsights.azure.com'
    $util = 'global.handler.control.monitor.azure.com login.microsoftonline.com management.azure.com'
    $two = 'login.microsoftonline.com management.azure.com'
    # Tested: every host name that the command resolved or connected to, sorted.
    $hostCases = Join-ShellCase @(
        @{ Name = 'A1'; Case = 'Test-ArcConnectivity'; Tested = $arc }
        @{ Name = 'A2'; Case = 'Test-ArcConnectivity with a workspace ID and without -IncludeAMA'; Tested = $arc }
        @{ Name = 'A3'; Case = 'Test-ArcConnectivity -IncludeAMA without a workspace ID'; Tested = $ama }
        @{ Name = 'A4'; Case = 'Test-ArcConnectivity -IncludeAMA with a workspace ID'; Tested = "$own $ama" }
        @{ Name = 'C1'; Case = 'Test-Connectivity without a workspace ID'; Tested = $util }
        @{ Name = 'C2'; Case = 'Test-Connectivity with a workspace ID'; Tested = "$own $util" }
        @{ Name = 'C3'; Case = 'Test-Connectivity with -Endpoints and a workspace ID'; Tested = 'a.test' }
        @{ Name = 'P1'; Case = 'Test-NetworkPaths without a workspace ID'; Tested = $two }
        @{ Name = 'P2'; Case = 'Test-NetworkPaths with a workspace ID'; Tested = "$own $two" }
        @{ Name = 'Q1'; Case = 'Test-ArcPrerequisites without a workspace ID'; Tested = $two }
        @{ Name = 'Q2'; Case = 'Test-ArcPrerequisites with a workspace ID'; Tested = "$own $two" }
    )
    # A malformed ID leaves the hosts of the run without an ID.
    $badCases = Join-ShellCase @(foreach ($entry in @{ Command = 'Test-ArcConnectivity'; Tested = $ama }, @{ Command = 'Test-Connectivity'; Tested = $util }, @{ Command = 'Test-NetworkPaths'; Tested = $two }) {
            foreach ($form in 'a word', 'a GUID with a line break after it', 'a GUID with text before it') { $entry + @{ Form = $form } }
        })
    $beatCases = Join-ShellCase @(foreach ($zone in 'East', 'West') {
            foreach ($form in 'text with Z', 'text with an offset', 'text without a zone', 'a UTC date', 'a local date', 'a date without a kind', 'text without a zone, read under the Thai culture') {
                @{ Zone = $zone; Form = $form }
            }
        })
    $zoneCases = Join-ShellCase @(@{ Zone = 'East'; Offset = 120 }, @{ Zone = 'West'; Offset = -420 })
}

Describe 'Default hosts in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'hosts')
        $null = [System.IO.Directory]::CreateDirectory($work)

        $scenarios = @'
param([string]$Source, [string]$Work, [string]$Zone)
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$($PSVersionTable.PSEdition)-$Zone.log")
Import-Module ([System.IO.Path]::Combine($Source, 'Powershell', 'AzureArcFramework.psd1')) -Force -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework
# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) $text = try { & $Body } catch { "threw: $($_.Exception.Message)" }; [pscustomobject]@{ Name = $Name; Text = [string]$text } }

# H: AMA heartbeats, 3 and 60 minutes old.
function global:Invoke-AzOperationalInsightsQuery { [CmdletBinding()] param([string]$WorkspaceId, [string]$Query) $global:Query = $Query; if ("$global:Beat" -eq 'refuse') { throw 'query refused' }; [pscustomobject]@{ Results = @([pscustomobject]@{ LastHeartbeat = $global:Beat }) } }
& $module { function script:Get-RemoteServiceStatus { param([string]$Name, [string]$ServerName) [pscustomobject]@{ Name = $Name; Status = 'Running'; StartType = 'Automatic' } } }
function Get-Beat { param($Value, [hashtable]$With = @{}) $global:Beat = $Value; $global:Query = ''; (& $module { param($w) Get-LastHeartbeat -ServerName 'SRV1' -WorkspaceId 'ws' -AgentType 'AMA' @w } $With).AMA }
$invariant = [cultureinfo]::InvariantCulture
$forms = [ordered]@{
    'text with Z' = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $invariant) }
    'text with an offset' = { param($t) $t.AddHours(5.5).ToString("yyyy-MM-dd'T'HH:mm:ss'+05:30'", $invariant) }
    'text without a zone' = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss", $invariant) }
    'a UTC date' = { param($t) $t }
    'a local date' = { param($t) $t.ToLocalTime() }
    'a date without a kind' = { param($t) [datetime]::SpecifyKind($t, 'Unspecified') }
    'text without a zone, read under the Thai culture' = { param($t) $t.ToString('MM/dd/yyyy HH:mm:ss', $invariant) }
}
Get-Case "$Zone offset" { [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes }
$thread = [System.Threading.Thread]::CurrentThread; $culture = $thread.CurrentCulture
foreach ($form in $forms.Keys) {
    Get-Case "$Zone $form" {
        # The Thai calendar reads the year 2026 as another year.
        if ($form -eq 'text without a zone, read under the Thai culture') { $thread.CurrentCulture = [cultureinfo]'th-TH' }
        try { @(foreach ($age in 3, 60) { (Get-Beat (& $forms[$form] ([datetime]::UtcNow.AddMinutes(-$age)))).Status }) -join ',' } finally { $thread.CurrentCulture = $culture }
    }
}
Get-Case "$Zone kind" { @(foreach ($form in $forms.Keys) { (Get-Beat (& $forms[$form] ([datetime]::UtcNow))).LastHeartbeat.Kind }) -join ',' }
if ($Zone -ne 'East') { return }
foreach ($answer in 'not a date', '', 'refuse') { Get-Case "beat $answer" { $beat = Get-Beat $answer; "$($beat.Status);date=$($null -ne $beat.LastHeartbeat);error=$(-not [string]::IsNullOrEmpty($beat.Error))" } }
# The look-back time in the text of the query, without and with -LookbackHours.
Get-Case 'lookback' { @(foreach ($hours in @{}, @{ LookbackHours = 6 }) { $null = Get-Beat '' $hours; [regex]::Match($global:Query, 'TimeGenerated > [^\r\n]*').Value }) -join '|' }

# The other stubs. Reset-Stub gives a healthy server.
function Reset-Stub { $global:Stub = @{ Hosts = [System.Collections.ArrayList]::new(); Tls = [System.Collections.ArrayList]::new(); TcpFail = @(); SslFail = @(); Dns = 'address' } }
function global:Test-Connection { [CmdletBinding()] param([string]$ComputerName, [int]$Count) [pscustomobject]@{ Address = '10.0.0.1'; ResponseTime = 12 } }
function global:Resolve-DnsName {
    [CmdletBinding()] param([string]$Name)
    $null = $global:Stub.Hosts.Add($Name)
    # As the cmdlet answers: only address records have IPAddress.
    $alias = [pscustomobject]@{ Name = $Name; Type = 'CNAME'; NameHost = 'alias.test' }
    switch ($global:Stub.Dns) {
        'address' { [pscustomobject]@{ Name = $Name; Type = 'A'; IPAddress = '10.0.0.2' } }
        'alias and addresses' { $alias; [pscustomobject]@{ Name = 'alias.test'; Type = 'AAAA'; IPAddress = 'fd00::2' }; [pscustomobject]@{ Name = 'alias.test'; Type = 'A'; IPAddress = '10.0.0.2' } }
        'alias only' { $alias }
        # The cmdlet writes this error. It throws only for a caller that asks for Stop.
        'no name' { if ("$ErrorActionPreference" -eq 'Stop') { throw "$Name : DNS name does not exist" } }
    }
}
function global:Test-NetConnection {
    [CmdletBinding()] param([string]$ComputerName, [int]$Port)
    $null = $global:Stub.Hosts.Add($ComputerName)
    [pscustomobject]@{ TcpTestSucceeded = $global:Stub.TcpFail -notcontains $ComputerName; PingReplyDetails = $null }
}
function global:Start-Sleep { [CmdletBinding()] param([int]$Seconds, [int]$Milliseconds) }
function global:Get-WmiObject { [CmdletBinding()] param([Parameter(Position = 0)][string]$Class, [string]$ComputerName, [string]$Filter) [pscustomobject]@{ Version = '10.0.20348'; Caption = 'os'; FreeSpace = 50GB } }
function global:Invoke-Command { [CmdletBinding()] param([string]$ComputerName, [scriptblock]$ScriptBlock) [version]'5.1' }
& $module {
    function script:Test-SslConnection { param([string]$HostName, [int]$Port) $null = $global:Stub.Tls.Add($HostName); if ($global:Stub.SslFail -contains $HostName) { return @{ Success = $false; Error = 'handshake refused' } }; @{ Success = $true; Protocol = 'Tls12'; Certificate = @{ Subject = 'CN=x' } } }
    function script:Get-ProxyConfiguration { param([string]$ServerName) @{ ProxyEnabled = $true } }
    function script:Get-TLSConfiguration { param([string]$ServerName) $null }
    function script:Test-TLSConfiguration { param([string]$ServerName) @{ Success = $true; Details = 'ok' } }
    foreach ($name in 'Get-SystemState', 'Get-ArcAgentConfig', 'Get-LastHeartbeat', 'Get-AMAConfig', 'Get-DataCollectionStatus', 'Get-DCRAssociationStatus', 'Test-AMAConnectivity', 'Get-ArcAgentLogs', 'Get-AMALogs', 'Get-SystemLogs', 'Get-SecurityLogs') {
        Set-Item -Path "Function:script:$name" -Value { @{} }
    }
}
$id = 'aBcDeF12-2222-3333-4444-555555555555'
# The hosts of the DNS and TCP tests, and those of the TLS tests when they differ.
function Get-Tested {
    $hosts, $tls = foreach ($list in $global:Stub.Hosts, $global:Stub.Tls) { @($list | Sort-Object -Unique) -join ' ' }
    if ($tls -and $tls -ne $hosts) { "$hosts tls=$tls" } else { $hosts }
}
function Get-Arc { param([hashtable]$With = @{}) & $module { param($w) Test-ArcConnectivity -ServerName 'SRV1' @w -ErrorAction SilentlyContinue } $With }
function Get-Util { param([hashtable]$With = @{}) Test-Connectivity -ServerName 'SRV1' @With -WarningAction SilentlyContinue }
function Get-Paths { param([hashtable]$With = @{}) @(& $module { param($w) Test-NetworkPaths -ServerName 'SRV1' @w } $With) }
function Get-Advice { param($Result) if ($Result.PSObject.Properties['Recommendations']) { @($Result.Recommendations | ForEach-Object { "$($_.Issue)$(if ($_.Contains('Endpoints')) { ':' + $_.Endpoints })" }) -join '|' } }
function Get-PathText { param($Rows) @($Rows | Where-Object { $_.Endpoint -eq 'AMA Log Analytics' } | ForEach-Object { "$($_.Target),success=$(if ($null -eq $_.Success) { 'null' } else { $_.Success }),error=$($_.Error),note=$($_['NotTested'])" }) -join '|' }

# The hosts.
Reset-Stub; Get-Case 'A1' { $null = Get-Arc; Get-Tested }
Reset-Stub; Get-Case 'A2' { $null = Get-Arc @{ WorkspaceId = $id }; Get-Tested }
Reset-Stub; Get-Case 'A3' { $null = Get-Arc @{ IncludeAMA = $true }; Get-Tested }
Reset-Stub; Get-Case 'A4' { $null = Get-Arc @{ IncludeAMA = $true; WorkspaceId = $id }; Get-Tested }
$one = @{ only = @{ Host = 'a.test'; Port = 443; Required = $true } }
Reset-Stub; Get-Case 'C1' { $null = Get-Util; Get-Tested }
Reset-Stub; Get-Case 'C2' { $null = Get-Util @{ WorkspaceId = $id }; Get-Tested }
Reset-Stub; Get-Case 'C3' { $null = Get-Util @{ Endpoints = $one; WorkspaceId = $id }; Get-Tested }
Reset-Stub; Get-Case 'P1' { $null = Get-Paths; Get-Tested }
Reset-Stub; Get-Case 'P2' { $null = Get-Paths @{ WorkspaceId = $id }; Get-Tested }
Reset-Stub; Get-Case 'Q1' { $r = Test-ArcPrerequisites -ServerName 'SRV1'; if (-not $r.Success) { throw $r.Error }; Get-Tested }
Reset-Stub; Get-Case 'Q2' { $r = Test-ArcPrerequisites -ServerName 'SRV1' -WorkspaceId $id; if (-not $r.Success) { throw $r.Error }; Get-Tested }

# The note about the workspace ID, with the status and the advice beside it.
function Get-ArcText { param($Result) "$($Result.Status);$($Result.Endpoints.Count);$(Get-Advice $Result);$($Result.NotTested -join '|')" }
Reset-Stub
Get-Case 'N1' { Get-ArcText (Get-Arc @{ IncludeAMA = $true }) }
Get-Case 'N2' { Get-ArcText (Get-Arc @{ IncludeAMA = $true; WorkspaceId = $id }) }
Get-Case 'N3' { Get-ArcText (Get-Arc) }
$global:Stub.SslFail = 'login.microsoftonline.com'
Get-Case 'N4' { Get-ArcText (Get-Arc @{ IncludeAMA = $true }) }
Reset-Stub
Get-Case 'N5' { $r = Get-Util; "$($r.OverallStatus);$($r.EndPoints.Count);$($r.NotTested -join '|')" }
Get-Case 'N6' { $r = Get-Util @{ WorkspaceId = $id }; "$($r.OverallStatus);$($r.EndPoints.Count);$($r.NotTested -join '|')" }
Get-Case 'N7' { $r = Get-Util @{ Endpoints = $one }; "$($r.OverallStatus);$($r.EndPoints.Count);$($r.NotTested -join '|')" }
Get-Case 'N8' { Get-PathText (Get-Paths) }
Get-Case 'T1' { $r = Test-Connectivity 'SRV1' $null 60 -WarningAction SilentlyContinue; "$($r.OverallStatus);$($r.EndPoints.Count);$($r.NotTested.Count)" }
Get-Case 'T2' { (& $module { param($w) Test-ArcConnectivity 'SRV1' 30 $w -ErrorAction SilentlyContinue } $Work).Status }
$diagnostics = @{ ServerName = 'SRV1'; OutputPath = $Work; WarningAction = 'SilentlyContinue' }
Get-Case 'N9' { Get-PathText (Start-ArcDiagnostics @diagnostics).Connectivity.NetworkPaths }
Get-Case 'N10' { Get-PathText (Start-ArcDiagnostics @diagnostics -WorkspaceId $id).Connectivity.NetworkPaths }
$global:Stub.TcpFail = "$id.ods.opinsights.azure.com"
Get-Case 'F1' { Get-ArcText (Get-Arc @{ IncludeAMA = $true; WorkspaceId = $id }) }
Get-Case 'F2' { (Get-Util @{ WorkspaceId = $id }).OverallStatus }
Reset-Stub; $null = Get-Arc @{ IncludeAMA = $true }; $defaults = @($global:Stub.Hosts | Sort-Object -Unique)
Get-Case 'F3' { @(foreach ($name in $defaults) { $global:Stub.TcpFail = $name; "$name=$((Get-Arc @{ IncludeAMA = $true }).Status)" }) -join ' ' }

# A malformed ID.
$bad = [ordered]@{ 'a word' = 'bad-id'; 'a GUID with a line break after it' = "$id`n"; 'a GUID with text before it' = "x$id" }
foreach ($form in $bad.Keys) {
    $with = @{ WorkspaceId = $bad[$form] }
    Reset-Stub; Get-Case "Test-ArcConnectivity $form" { $r = Get-Arc ($with + @{ IncludeAMA = $true }); "$($r.Status);$($r.Endpoints['Log Analytics'].TCP.Error);tested=$(Get-Tested);$(Get-Advice $r)" }
    Reset-Stub; Get-Case "Test-Connectivity $form" { $r = Get-Util $with; "$($r.OverallStatus);$($r.EndPoints['Log Analytics'].TestResults[0].Error);tested=$(Get-Tested);" }
    Reset-Stub; Get-Case "Test-NetworkPaths $form" { $p = @(Get-Paths $with | Where-Object { $_.Endpoint -eq 'AMA Log Analytics' }); "$(if ($p[0].Success -eq $false) { 'Failed' });$($p[0].Error);tested=$(Get-Tested);$($p[0]['NotTested'])" }
}

# D: DNS answers. The TLS failure makes the command give advice.
foreach ($answer in 'alias and addresses', 'alias only', 'no name') {
    Reset-Stub; $global:Stub.Dns = $answer; $global:Stub.SslFail = 'login.microsoftonline.com'
    Get-Case "D $answer" { $r = Get-Arc; $d = $r.Endpoints['Azure Resource Manager'].DNS; "$($d.Success);$(if ($d.Success) { $d.IPs -join ' ' } else { $d.Error });$(@($r.Recommendations | ForEach-Object { $_.Issue }) -join '|')" }
}
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $before = if ($env:GITHUB_ACTIONS -eq 'true') { [string](tzutil.exe /g) } else { $null }
        try {
            # South Africa and Arizona have no daylight saving time.
            foreach ($run in @(@{ Zone = 'East'; Id = 'South Africa Standard Time' }, @{ Zone = 'West'; Id = 'US Mountain Standard Time' })) {
                if ($before) { tzutil.exe /s $run.Id }
                foreach ($shell in (Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{ Source = $source; Work = $work; Zone = $run.Zone })) { $script:Runs["$($run.Zone) $($shell.Shell)"] = $shell }
            }
        }
        finally { if ($before) { tzutil.exe /s $before } }

        # Fails the row unless the child reported the shell the row names.
        function Get-Text {
            param([string]$Edition, [string]$Major, [string]$Name, [string]$Zone = 'East')
            $run = $script:Runs["$Zone $Edition"]
            $run.Edition | Should -BeExactly $Edition
            ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
            $cases = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
            $cases[0].Text
        }
        $script:Note = 'Log Analytics was not tested: its host name starts with the workspace ID, and no -WorkspaceId was given.'
        $script:NotGuid = 'Workspace ID is not a GUID (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx).'
        $script:Own = 'aBcDeF12-2222-3333-4444-555555555555.ods.opinsights.azure.com'
    }

    It '<Name> <Case> tests exactly its own hosts in <Edition>' -ForEach $hostCases {
        Get-Text $Edition $Major $Name | Should -BeExactly $Tested
    }

    It 'N1 Test-ArcConnectivity succeeds and says that Log Analytics was not tested in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N1' | Should -BeExactly "Success;6;;$Note"
        Get-Text $Edition $Major 'N2' | Should -BeExactly 'Success;7;;'
        Get-Text $Edition $Major 'N3' | Should -BeExactly 'Success;5;;'
    }

    It 'N4 the note adds no advice when another endpoint fails in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N4' | Should -BeExactly "Failed;6;SSL/TLS:Azure Active Directory;$Note"
    }

    It 'N5 Test-Connectivity succeeds and says that Log Analytics was not tested in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N5' | Should -BeExactly "Success;3;$Note"
        Get-Text $Edition $Major 'N6' | Should -BeExactly 'Success;4;'
        Get-Text $Edition $Major 'N7' | Should -BeExactly 'Success;1;'
    }

    It 'N8 Test-NetworkPaths says that Log Analytics was not tested in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N8' | Should -BeExactly ",success=null,error=,note=$Note"
    }

    It 'N9 Start-ArcDiagnostics passes its workspace ID to Test-NetworkPaths in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N9' | Should -BeExactly ",success=null,error=,note=$Note"
        Get-Text $Edition $Major 'N10' | Should -BeExactly "$Own,success=True,error=,note="
    }

    It 'T1 the third argument of Test-Connectivity and of Test-ArcConnectivity is not the workspace ID in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T1' | Should -BeExactly 'Success;3;1'
        Get-Text $Edition $Major 'T2' | Should -BeExactly 'Success'
    }

    It 'F1 a workspace host that does not answer fails the result in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F1' | Should -BeExactly 'Failed;7;TCP Connectivity:Log Analytics|Proxy Configuration;'
        Get-Text $Edition $Major 'F2' | Should -BeExactly 'Failed'
    }

    It 'F3 Test-ArcConnectivity fails when any one of its default hosts does not answer in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F3' | Should -BeExactly 'agentserviceapi.guestconfiguration.azure.com=Failed gbl.his.arc.azure.com=Failed global.handler.control.monitor.azure.com=Failed guestnotificationservice.azure.com=Failed login.microsoftonline.com=Failed management.azure.com=Failed'
    }

    It 'B1 <Command> fails for <Form> as the workspace ID and does not send it in <Edition>' -ForEach $badCases {
        $advice = if ($Command -eq 'Test-ArcConnectivity') { 'Workspace ID:Log Analytics' } else { '' }
        Get-Text $Edition $Major "$Command $Form" | Should -BeExactly "Failed;$NotGuid;tested=$Tested;$advice"
    }

    It 'D1 a DNS answer with an alias and addresses succeeds with the addresses in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'D alias and addresses' | Should -BeExactly 'True;fd00::2 10.0.0.2;SSL/TLS'
    }

    It 'D2 a DNS answer with an alias only fails in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'D alias only' | Should -BeExactly "False;The name 'management.azure.com' has no address record.;DNS Resolution|SSL/TLS"
    }

    It 'D3 a name that does not exist fails with the DNS error in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'D no name' | Should -BeExactly 'False;management.azure.com : DNS name does not exist;DNS Resolution|SSL/TLS'
    }

    It 'H1 an AMA heartbeat as <Form> is healthy after 3 minutes and critical after 60, <Zone> of UTC in <Edition>' -ForEach $beatCases {
        Get-Text $Edition $Major "$Zone $Form" $Zone | Should -BeExactly 'Healthy,Critical'
    }

    It 'H3 the returned AMA heartbeat is in UTC for each form, <Zone> of UTC in <Edition>' -ForEach $zoneCases {
        Get-Text $Edition $Major "$Zone kind" $Zone | Should -BeExactly 'Utc,Utc,Utc,Utc,Utc,Utc,Utc'
    }

    It 'H2 text that is not a date gives an error and no date in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'beat not a date' | Should -BeExactly 'Error;date=False;error=True'
    }

    It 'H4 a query without a heartbeat gives NoHeartbeat, and a refused query an error, in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'beat ' | Should -BeExactly 'NoHeartbeat;date=False;error=False'
        Get-Text $Edition $Major 'beat refuse' | Should -BeExactly 'Error;date=False;error=True'
    }

    It 'H5 the AMA heartbeat query looks back 24 hours, or the hours of -LookbackHours, in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'lookback' | Should -BeExactly 'TimeGenerated > ago(24h)|TimeGenerated > ago(6h)'
    }

    It 'H0 the heartbeat rows ran <Zone> of UTC on the runner in <Edition>' -ForEach $zoneCases {
        $expected = if ($env:GITHUB_ACTIONS -eq 'true') { $Offset } else { [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes }
        Get-Text $Edition $Major "$Zone offset" $Zone | Should -BeExactly ([string]$expected)
    }
}

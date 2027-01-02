# tests/Powershell/unit/ExportedCommands.TwoShells.Tests.ps1
#
# The exported commands, and the collectors they call, in Windows PowerShell 5.1
# and in PowerShell 7: one child process per shell, with the module imported.
# Network, WMI, service and Azure commands are global stubs in the child. The
# expected values are written in the rows; no row compares one shell with the
# other.
#
# On a GitHub Actions runner the time zone is UTC+2 while the children run,
# because the heartbeat defect does not show in UTC. No other machine's time zone
# is changed.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    function Join-ShellCase { param([hashtable[]]$Case) foreach ($entry in $Case) { foreach ($shell in $shellCases) { $entry + $shell } } }
    $pingCases = Join-ShellCase @(
        @{ Reply = 'ResponseTime'; Time = '12' }
        @{ Reply = 'Latency'; Time = '34' }
        @{ Reply = 'Neither'; Time = '' }
    )
    $firewallCases = Join-ShellCase @(@{ Active = 'One'; Sets = '3' }, @{ Active = 'Two'; Sets = '3' }, @{ Active = 'Three'; Sets = '1' })
    $folderCases = Join-ShellCase @(@{ Folder = 'utils' }, @{ Folder = 'core' }, @{ Folder = 'AI' })
    $ignoreCases = Join-ShellCase @(
        @{ Command = 'New-ArcDeployment'; Expected = 'CommandGenerated' }
        @{ Command = 'Deploy-ArcAgent'; Expected = 'threw: Prerequisites not met: none' }
        @{ Command = 'Invoke-ArcAnalysis'; Expected = 'error=True shown=0' }
        @{ Command = 'Start-ArcRemediation'; Expected = 'Failed: health boom' }
        @{ Command = 'Start-ArcDiagnostics'; Expected = 'proxy=null' }
        @{ Command = 'Start-ArcTroubleshooter'; Expected = 'state error= proxy=null' }
        @{ Command = 'Test-Connectivity'; Expected = 'Success ip=null' }
    )
}

Describe 'Exported commands in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'twoshells')
        $null = [System.IO.Directory]::CreateDirectory($work)

        # One copy of the module per loader folder, each with one file that does not parse.
        foreach ($folder in 'utils', 'core', 'AI') {
            $copy = [System.IO.Path]::Combine($work, "broken-$folder")
            $null = [System.IO.Directory]::CreateDirectory($copy)
            Microsoft.PowerShell.Management\Copy-Item -LiteralPath ([System.IO.Path]::Combine($source, 'Powershell')) -Destination $copy -Recurse
            Microsoft.PowerShell.Management\Copy-Item -LiteralPath ([System.IO.Path]::Combine($source, 'config')) -Destination $copy -Recurse
            [System.IO.File]::WriteAllText([System.IO.Path]::Combine($copy, 'Powershell', $folder, 'Broken.ps1'), 'function Broken {')
        }

        $scenarios = @'
param([string]$Source, [string]$Work)
$edition = $PSVersionTable.PSEdition
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$edition.log")
$manifest = [System.IO.Path]::Combine($Source, 'Powershell', 'AzureArcFramework.psd1')
Import-Module $manifest -Force -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework

function Out-Case { param([string]$Name, [object]$Text) [pscustomobject]@{ Name = $Name; Text = [string]$Text } }
# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) try { Out-Case $Name (& $Body) } catch { Out-Case $Name "threw: $($_.Exception.Message)" } }
function Get-Error { param($Result) $p = $Result.PSObject.Properties['Error']; if ($null -eq $p -or $null -eq $p.Value) { '' } elseif ($p.Value -is [System.Collections.IDictionary]) { $p.Value['Message'] } else { $p.Value } }
function Test-Transcribing { try { $null = Stop-Transcript; $true } catch { $false } }

# State that the stubs read. Reset-Stub gives a healthy server.
function Reset-Stub {
    $global:Stub = @{ Ping = 'ResponseTime'; DnsFail = $false; TcpFail = @(); TcpReply = $false; SslFail = @(); ProxyEnabled = $null; ProxyFail = $false; Tls12 = $true
        Remote = $true; Service = 'Running'; RunFirewall = $false; RunUpdates = $false; Calls = [System.Collections.ArrayList]::new(); Heartbeat = $null; Machine = $null }
}
function global:Test-Connection {
    [CmdletBinding()] param([string]$ComputerName, [int]$Count, [switch]$Quiet)
    if ($Quiet) { return $true }
    switch ($global:Stub.Ping) {
        'ResponseTime' { [pscustomobject]@{ Address = '10.0.0.1'; ResponseTime = 12 } }
        'Latency' { [pscustomobject]@{ Address = [ipaddress]'10.0.0.1'; Latency = 34; Status = [System.Net.NetworkInformation.IPStatus]::Success } }
        'Neither' { [pscustomobject]@{ Address = '10.0.0.1' } }
        'TimedOut' { [pscustomobject]@{ Address = $null; Latency = 0; Status = [System.Net.NetworkInformation.IPStatus]::TimedOut } }
    }
}
function global:Resolve-DnsName { [CmdletBinding()] param([string]$Name) if ($global:Stub.DnsFail) { throw 'dns boom' }; [pscustomobject]@{ IPAddress = '10.0.0.2' } }
function global:Test-NetConnection {
    [CmdletBinding()] param([string]$ComputerName, [int]$Port)
    # The cmdlet pings only when the TCP connection fails.
    $failed = $global:Stub.TcpFail -contains '*' -or $global:Stub.TcpFail -contains $ComputerName
    [pscustomobject]@{ TcpTestSucceeded = -not $failed; PingReplyDetails = $(if ($failed) { [pscustomobject]@{ Status = [System.Net.NetworkInformation.IPStatus]::Success; RoundtripTime = 7 } }) }
}
function global:Invoke-Command {
    [CmdletBinding()] param([string]$ComputerName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    $text = [string]$ScriptBlock
    $null = $global:Stub.Calls.Add("remote:$ComputerName$(if ($text -match 'Restart-Service') { ':restart' })")
    if (-not $global:Stub.Remote) { throw 'remote boom' }
    if ($text -match 'netsh') {
        if ($global:Stub.ProxyFail) { throw 'proxy boom' }
        $settings = [pscustomobject]@{ ProxyEnable = 0 }
        if ($null -ne $global:Stub.ProxyEnabled) { $settings = [pscustomobject]@{ ProxyEnable = [int]$global:Stub.ProxyEnabled; ProxyServer = 'p'; ProxyOverride = '' } }
        return @{ WinHTTP = 'direct'; WinINet = $settings; Environment = $null }
    }
    if ($text -match 'SCHANNEL') { if ($null -eq $global:Stub.Tls12) { throw 'registry boom' }; return @{ Protocol = 'TLS 1.2'; Enabled = $global:Stub.Tls12 } }
    if ($text -match 'FwPolicy2') { if ($global:Stub.RunFirewall) { return (& $ScriptBlock) }; return @{ DomainProfile = $true; Rules = @() } }
    if ($text -match 'LocalMachine\\My') { return @{ Subject = 'CN=Arc'; IsValid = $true } }
    if ($text -match 'Update.Session') { if ($global:Stub.RunUpdates) { return (& $ScriptBlock) }; return @{ InstalledHotfixes = 3 } }
}
# PowerShell 7 gets these objects without methods, so the stubs have none.
function global:Get-WmiObject {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Class, [string]$ComputerName, [string]$Filter)
    $null = $global:Stub.Calls.Add("wmi:$ComputerName")
    switch ($Class) {
        'Win32_OperatingSystem' { [pscustomobject]@{ Version = '10.0.20348'; BuildNumber = '20348'; ServicePackMajorVersion = 0; OSArchitecture = '64-bit'; FreePhysicalMemory = 4194304
                LastBootUpTime = '20260102030000.000000+060'; InstallDate = '20250102030000.000000+000' } }
        'Win32_QuickFixEngineering' { foreach ($id in 1, 2) { [pscustomobject]@{ HotFixID = "KB$id" } } }
        'Win32_Processor' { [pscustomobject]@{ Name = 'cpu'; NumberOfCores = 4; LoadPercentage = 25 } }
        'Win32_ComputerSystem' { [pscustomobject]@{ TotalPhysicalMemory = 8589934592 } }
        'Win32_LogicalDisk' { [pscustomobject]@{ Size = 107374182400; FreeSpace = 53687091200 } }
        'Win32_NetworkAdapterConfiguration' { [pscustomobject]@{ IPEnabled = $true; Description = 'eth'; IPAddress = @('10.0.0.1'); IPSubnet = @('255.0.0.0'); DefaultIPGateway = @(); DNSServerSearchOrder = @() } }
    }
}
function global:Get-CimInstance {
    [CmdletBinding()] param([string]$ClassName, [string]$Filter, [string]$ComputerName)
    $null = $global:Stub.Calls.Add("service:$ComputerName")
    if ($global:Stub.Service -eq 'Fail' -or ($global:Stub.Service -eq 'FailAma' -and $Filter -match 'AzureMonitorAgent')) { throw 'service boom' }
    if ($global:Stub.Service -eq 'Absent') { return }
    [pscustomobject]@{ Name = 'svc'; State = 'Running'; StartMode = 'Auto'; DisplayName = 'svc' }
}
function global:Get-Service { [CmdletBinding()] param([string]$Name, [string]$ComputerName) $null = $global:Stub.Calls.Add('get-service'); [pscustomobject]@{ Name = $Name; Status = 'Running'; StartType = 'Automatic' } }
# Admin shares: only the agent's state files exist.
function global:Test-Path {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [string]$PathType = 'Any')
    $target = "$Path$LiteralPath"
    if ($target.StartsWith('\\')) { return ($target -match '\\(agentconfig|state)\.json\z' -and $null -ne $global:Stub.Heartbeat) }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $target -PathType $PathType
}
function global:Get-Content {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [switch]$Raw, $Encoding = 'UTF8')
    if ($Path -like '\\*state.json') { return $global:Stub.Heartbeat }
    Microsoft.PowerShell.Management\Get-Content -LiteralPath "$Path$LiteralPath" -Raw:$Raw -Encoding $Encoding
}
function global:Get-AzConnectedMachine { [CmdletBinding()] param([string]$Name) $global:Stub.Machine }
& $module {
    function script:Test-SslConnection {
        param([string]$HostName, [int]$Port)
        if ($global:Stub.SslFail -contains $HostName) { return @{ Success = $false; Error = 'handshake refused' } }
        @{ Success = $true; Protocol = 'Tls12'; Certificate = @{ Subject = 'CN=x' } }
    }
    function script:Test-DeploymentHealth { param([string]$ServerName, [switch]$ValidateAMA) if ($global:HealthFails) { throw 'health boom' }; @{ Success = $true } }
}
$global:HealthFails = $false

# S: categories. DaysToAnalyze keeps undated lines.
function Get-Common { param([string[]]$Lines) $r = Invoke-AIPatternAnalysis -LogPath 'unused' -LogContent $Lines; "$($r.Statistics.MostCommonCategory);$(Get-Error $r)" }
$storage = 'error: disk failure'; $network = 'error: network timeout'
Get-Case 'S1' { Get-Common $storage, $network, $network, $network }
Get-Case 'S1last' { Get-Common $network, $network, $network, $storage }
Get-Case 'S2' { Get-Common $storage, $storage, $network, $network }
Get-Case 'S2last' { Get-Common $network, $network, $storage, $storage }

# C: Test-Connectivity.
$one = @{ only = @{ Host = 'a.test'; Port = 443; Required = $true } }
function Get-Connectivity {
    param([hashtable]$Endpoints = $one)
    $r = Test-Connectivity -ServerName 'SRV1' -Endpoints $Endpoints -WarningAction SilentlyContinue
    $tests = foreach ($e in @($r.EndPoints.Values)) { foreach ($t in $e.TestResults) { "$($t.Type)=$($t.Success),$(if ($t.Type -eq 'TCP') { $t.ResponseTime } else { $t.Protocol }),$($t.Error)" } }
    $ping = $r.NetworkDetails['Ping']
    "$($r.OverallStatus);ping=$(if ($ping) { "$($ping.ResponseTime),$($ping.Address),$($ping.Address.GetType().Name)" });$($tests -join ';')"
}
foreach ($reply in 'ResponseTime', 'Latency', 'Neither') { Reset-Stub; $global:Stub.Ping = $reply; Get-Case "C1$reply" { Get-Connectivity } }
Reset-Stub; $global:Stub.SslFail = 'a.test'; Get-Case 'C2' { Get-Connectivity }
Reset-Stub; $global:Stub.TcpFail = 'a.test'; Get-Case 'C3' { Get-Connectivity }
Reset-Stub; $global:Stub.Ping = 'TimedOut'
Get-Case 'C4' { $r = Test-Connectivity -ServerName 'SRV1' -Endpoints $one -WarningAction SilentlyContinue -ErrorAction SilentlyContinue; "$($r.OverallStatus);$($r.NetworkDetails.Count);$($r.Error.Message)" }

# N: Test-ArcConnectivity, called in the module because it is not exported.
function Get-ArcConnectivity {
    $r = & $module { Test-ArcConnectivity -ServerName 'SRV1' -ErrorAction SilentlyContinue }
    $ping = $r.NetworkDetails['Ping']
    $issues = foreach ($i in $r.Recommendations) { "$($i.Issue)$(if ($i.Contains('Endpoints')) { ':' + @($i.Endpoints -split ', ').Count })" }
    $times = (@($r.Endpoints.Values | ForEach-Object { "$($_.TCP.ResponseTime)" } | Sort-Object -Unique) -join ',')
    "$($r.Status);$(Get-Error $r);ping=$(if ($ping) { "$($ping.ResponseTime),$($ping.Address),$($ping.Address.GetType().Name)" });rtt=$times;$($issues -join '|')"
}
foreach ($reply in 'ResponseTime', 'Latency', 'Neither') { Reset-Stub; $global:Stub.Ping = $reply; Get-Case "N1$reply" { Get-ArcConnectivity } }
Reset-Stub; $global:Stub.TcpFail = 'login.microsoftonline.com'; Get-Case 'N2' { Get-ArcConnectivity }
Reset-Stub; $global:Stub.TcpFail = '*'; $global:Stub.DnsFail = $true; $global:Stub.Tls12 = $null; $global:Stub.ProxyFail = $true; Get-Case 'N3' { Get-ArcConnectivity }
Reset-Stub; $global:Stub.TcpFail = 'login.microsoftonline.com'; $global:Stub.SslFail = 'management.azure.com'; $global:Stub.Tls12 = $false; $global:Stub.ProxyEnabled = 1; Get-Case 'N4' { Get-ArcConnectivity }
Reset-Stub; $global:Stub.Ping = 'TimedOut'; Get-Case 'N5' { Get-ArcConnectivity }
Reset-Stub; $global:Stub.SslFail = @('login.microsoftonline.com', 'management.azure.com', 'guestnotificationservice.azure.com', 'gbl.his.arc.azure.com', 'agentserviceapi.guestconfiguration.azure.com')
Get-Case 'N6' { $r = & $module { Test-ArcConnectivity -ServerName 'SRV1' }; "$($r.Status);$(Get-Error $r);ssl=$(@($r.Endpoints.Values | ForEach-Object { "$($_.SSL.Success)" } | Sort-Object -Unique) -join ',');$(@($r.Recommendations | Where-Object { $_ }).Count)" }
Reset-Stub; $global:Stub.TcpFail = 'login.microsoftonline.com'
Get-Case 'P1' { @(& $module { Test-NetworkPaths -ServerName 'SRV1' } | ForEach-Object { "$($_.Success),$($_.LatencyMS)" }) -join ';' }

# G: Get-SystemState.
function Get-State {
    param([hashtable]$Switches = @{}, [string]$Server = 'SRV1')
    $r = & $module { param($s, $n) Get-SystemState -ServerName $n @s -WarningVariable w -WarningAction SilentlyContinue; $global:Warned = @($w).Count } $Switches $Server 2>$null
    $agents = foreach ($a in $r.Agents.Arc, $r.Agents.AMA) { if ($a.Count) { "$($a.Installed),$($a.Status),$($a.StartType)" } else { 'none' } }
    [pscustomobject]@{
        Error = Get-Error $r; Agents = $agents -join ';'; Keys = (@($r.PSObject.Properties.Name) | Sort-Object) -join ','
        Os = "$($r.OS['Version']),$(if ($r.OS.Count) { $r.OS.LastBoot.ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ',' + $r.OS.InstallDate.ToUniversalTime().ToString('yyyy-MM-dd HH:mm') })"
        Rest = "$($r.Hardware.Memory.FreeGB),$(@($r.Network.Adapters).Count),$($r.Security.TLS.Enabled),$($r.Security.WindowsUpdate.InstalledHotfixes),$($r.Agents.Arc.Configuration.ServerName)"
    }
}
Reset-Stub
Get-Case 'G1' { $s = Get-State; "$($s.Error);$($s.Agents);$($s.Os);$($s.Rest);$($s.Keys)" }
Get-Case 'G2' { $s = Get-State @{ IncludeAMA = $true }; "$($s.Error);$($s.Agents)" }
$global:Stub.Service = 'Absent'; Get-Case 'G3' { $s = Get-State @{ IncludeAMA = $true }; "$($s.Error);$($s.Agents)" }
$global:Stub.Service = 'Fail'; Get-Case 'G4' { $s = Get-State; "$($s.Error);$($s.Agents);$($s.Os)" }
$global:Stub.Service = 'FailAma'; Get-Case 'G4Ama' { $s = Get-State @{ IncludeAMA = $true }; "$($s.Error);$($s.Agents)" }
Reset-Stub; Get-Case 'G5' { $null = Get-State @{ IncludeAMA = $true }; @($global:Stub.Calls | Sort-Object -Unique) -join ',' }
Reset-Stub; Get-Case 'G6' { $plain = Get-State; $before = $global:Warned; $detailed = Get-State @{ DetailedScan = $true }; "$before,$($global:Warned);$($plain.Keys -eq $detailed.Keys)" }

# G7 runs the firewall block itself. A real rule object has far more properties than the report needs.
function global:Get-NetFirewallRule { foreach ($name in 'Azure Arc', 'Other') { [pscustomobject]@{ DisplayName = $name; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; CimSystemProperties = 'x'; PolicyRuleSource = 'y' } } }
function global:New-Object { param([string]$ComObject) $fw = [pscustomobject]@{ CurrentProfileTypes = 7 }; Add-Member -InputObject $fw -MemberType ScriptMethod -Name FirewallEnabled -Value { $true } -PassThru }
Reset-Stub; $global:Stub.RunFirewall = $true
Get-Case 'G7' { $rules = @((& $module { Get-FirewallStatus -ServerName 'SRV1' }).Rules); "$($rules.Count):$(@($rules[0].PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',')" }
# G9 reads the three states for each set of active profiles, with one profile on at a time. As on Windows, the object refuses 0.
function global:New-Object {
    param([string]$ComObject)
    $fw = [pscustomobject]@{ CurrentProfileTypes = $global:Active; On = $global:On }
    Add-Member -InputObject $fw -MemberType ScriptMethod -Name FirewallEnabled -PassThru -Value { param($type) if ($type -notin 1, 2, 4) { throw 'Value does not fall within the expected range.' }; $type -eq $this.On }
}
function Get-Firewall {
    param([int[]]$Types)
    $sets = foreach ($global:Active in $Types) {
        @(foreach ($global:On in 1, 2, 4) { $f = & $module { Get-FirewallStatus -ServerName 'SRV1' } 3>$null; if ($f) { "$($f.DomainProfile),$($f.PrivateProfile),$($f.PublicProfile)" } else { 'null' } }) -join '|'
    }
    "$(@($sets).Count):$(@($sets | Select-Object -Unique) -join ';')"
}
Get-Case 'G9One' { Get-Firewall 1, 2, 4 }
Get-Case 'G9Two' { Get-Firewall 3, 5, 6 }
Get-Case 'G9Three' { Get-Firewall 7 }
function global:New-Object {
    param([string]$ComObject)
    $searcher = [pscustomobject]@{}; Add-Member -InputObject $searcher -MemberType ScriptMethod -Name GetTotalHistoryCount -Value { 1 }
    Add-Member -InputObject $searcher -MemberType ScriptMethod -Name QueryHistory -Value { [pscustomobject]@{ Date = [datetime]'2026-01-02'; Operation = 1 } }
    $session = [pscustomobject]@{ Searcher = $searcher }; Add-Member -InputObject $session -MemberType ScriptMethod -Name CreateUpdateSearcher -Value { $this.Searcher } -PassThru
}
Reset-Stub; $global:Stub.RunUpdates = $true
Get-Case 'G8' { $u = & $module { Get-WindowsUpdateStatus -ServerName 'SRV1' }; "$(@($u.Keys | Sort-Object) -join ',');$($u.InstalledHotfixes)" }
Remove-Item Function:\New-Object, Function:\Get-NetFirewallRule

# H: heartbeats, 2 minutes and 1 hour old.
$recent = [datetime]::UtcNow.AddMinutes(-2); $old = [datetime]::UtcNow.AddHours(-1)
function Get-Beat { param([string]$Agent = 'Arc', [string]$Workspace) $h = @{}; if ($Workspace) { $h.WorkspaceId = $Workspace }; $r = & $module { param($a, $h) Get-LastHeartbeat -ServerName 'SRV1' -AgentType $a @h } $Agent $h; $r.$Agent.Status }
Out-Case 'Offset' ([System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes)
function Get-UtcText { param([datetime]$Time) $Time.ToString("yyyy-MM-ddTHH:mm:ss", [cultureinfo]::InvariantCulture) + 'Z' }
Get-Case 'H1' { @(foreach ($time in $recent, $old) { Reset-Stub; $global:Stub.Heartbeat = '{"lastHeartbeat":"' + (Get-UtcText $time) + '"}'; Get-Beat }) -join ',' }
Get-Case 'H2' { @(foreach ($time in $recent, $old, $recent.ToLocalTime(), $old.ToLocalTime(), (Get-UtcText $recent), $null) { Reset-Stub; $global:Stub.Heartbeat = '{"lastHeartbeat":null}'; $global:Stub.Machine = [pscustomobject]@{ LastStatusChange = $time }; Get-Beat }) -join ',' }
foreach ($service in 'Absent', 'Fail') { Reset-Stub; $global:Stub.Service = $service; Get-Case "H3$service" { "$(Get-Beat);$(Get-Beat 'AMA' 'ws');$(@($global:Stub.Calls | Sort-Object -Unique) -join ',')" } }

# T: transcripts. Each command runs in its own folder.
$issue = @(@{ Component = 'Other' })
function Get-Folder { param([string]$Name) $f = [System.IO.Path]::Combine($Work, "$Name-$edition"); $null = [System.IO.Directory]::CreateDirectory($f); $f }
function Get-Logs { param([string]$Folder) @([System.IO.Directory]::GetFiles($Folder, '*.log') | ForEach-Object { [bool]([System.IO.File]::ReadAllText($_) -match 'transcript end') }) -join ',' }
Reset-Stub
Get-Case 'T1Remediation' { $r = Start-ArcRemediation -AnalysisResults $issue -ServerName 'SRV1' -LogPath (Get-Folder 'rw') -WhatIf -ErrorAction Stop; "$(@($r).Count),$($r.ServerName),open=$(Test-Transcribing)" }
Get-Case 'T1Troubleshooter' { $r = Start-ArcTroubleshooter -ServerName 'SRV1' -OutputPath (Get-Folder 'tw') -WhatIf -ErrorAction Stop -WarningAction SilentlyContinue; "$(@($r).Count),$($r.ServerName),open=$(Test-Transcribing)" }
Get-Case 'T2Remediation' { $f = Get-Folder 'rr'; $r = Start-ArcRemediation -AnalysisResults $issue -ServerName 'SRV1' -LogPath $f; "$(@($r).Count),$($r.ServerName),open=$(Test-Transcribing),ended=$(Get-Logs $f)" }
Reset-Stub; $global:Stub.TcpFail = '*'
$global:Session = $null
Get-Case 'T2Troubleshooter' { $f = Get-Folder 'tr'; $global:Session = Start-ArcTroubleshooter -ServerName 'SRV1' -OutputPath $f -AutoRemediate -WarningAction SilentlyContinue 2>$null; "$(@($global:Session).Count),$($global:Session.ServerName),open=$(Test-Transcribing),ended=$(Get-Logs $f)" }
Get-Case 'T3' { $restarts = @($global:Stub.Calls | Where-Object { $_ -like '*:restart' }).Count; "restarts=$restarts;$(@($global:Session.Remediation | ForEach-Object { $_.Actions } | ForEach-Object { $_.Status }) -join ',')" }

# A transcript that cannot start. The pipeline has no try around the command, as at a prompt.
foreach ($command in 'Remediation', 'Troubleshooter') {
    Get-Case "T4$command" {
        $shell = [powershell]::Create()
        $null = $shell.AddScript(@"
`$global:AzureArcFramework_LogPath = '$($global:AzureArcFramework_LogPath)'
Import-Module '$manifest' -WarningAction SilentlyContinue
function global:Start-Transcript { [CmdletBinding()] param(`$Path) `$PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new([System.IO.IOException]::new('locked'), 'x', 'OpenError', `$null)) }
& (Get-Module AzureArcFramework) { function script:Test-DeploymentHealth { @{ Success = `$true } }; function script:Get-SystemState { throw 'state boom' } }
if ('$command' -eq 'Remediation') { Start-ArcRemediation -AnalysisResults @(@{ Component = 'Other' }) -ServerName 'SRV1' -LogPath '$(Get-Folder 'rf')' }
else { Start-ArcTroubleshooter -ServerName 'SRV1' -OutputPath '$(Get-Folder 'tf')' }
"@)
        $r = @($shell.Invoke()); $ids = @($shell.Streams.Error | ForEach-Object { $_.FullyQualifiedErrorId } | Where-Object { $_ -match 'Transcript|VariableIsUndefined' })
        "$($r.Count),$($r[0].ServerName),errors=$($ids -join ';')"
    }
}

# I: -ErrorAction Ignore, inside a try.
Reset-Stub
function global:Get-Module { [CmdletBinding()] param([string]$Name, [switch]$ListAvailable) }
$deployment = @{ ServerName = 'SRV1'; ResourceGroupName = 'rg'; SubscriptionId = 's'; Location = 'l'; TenantId = 't' }
Get-Case 'INew-ArcDeployment' { (New-ArcDeployment @deployment -WhatIf -WarningAction SilentlyContinue -ErrorAction Ignore).Status }
$deployment.ResourceGroupName = 'a"b'
Get-Case 'R1' { "result=$((New-ArcDeployment @deployment -WhatIf -WarningAction SilentlyContinue -ErrorAction Ignore).Status)" }
Remove-Item Function:\Get-Module
& $module { function script:Test-ArcPrerequisites { param($ServerName, $WorkspaceId) @{ Success = $false; Error = 'none' } } }
# -ErrorAction Ignore returns before Write-Error in this command; the preference reaches it.
$global:ErrorActionPreference = 'Ignore'
Get-Case 'IDeploy-ArcAgent' { (Deploy-ArcAgent -ServerName 'SRV1' -WhatIf).Status }
$global:ErrorActionPreference = 'Continue'
class FailingTable : System.Collections.Hashtable { [bool] Contains([object]$Key) { if ($Key -eq 'ArcStatus') { throw 'status boom' }; return $false } }
$data = [FailingTable]::new()
Get-Case 'IInvoke-ArcAnalysis' {
    $all = @(Invoke-ArcAnalysis -DiagnosticData $data -ErrorAction Ignore 2>&1); $shown = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    "error=$((Get-Error $all[-1]) -match 'status boom') shown=$($shown.Count)"
}
$global:HealthFails = $true
Get-Case 'IStart-ArcRemediation' { $r = Start-ArcRemediation -AnalysisResults $issue -ServerName 'SRV1' -LogPath (Get-Folder 'ri') -ErrorAction Ignore; "$($r.Status): $(Get-Error $r)" }
$null = Test-Transcribing
$global:HealthFails = $false
function Get-Null { param($Value) if ($null -eq $Value) { 'null' } elseif ($Value -is [System.Collections.IDictionary]) { "$($Value['Message'])" } else { "$Value" } }
$global:Stub.ProxyFail = $true
Get-Case 'IStart-ArcDiagnostics' { $r = Start-ArcDiagnostics -ServerName 'SRV1' -OutputPath (Get-Folder 'di') -ErrorAction Ignore -WarningAction SilentlyContinue; "proxy=$(Get-Null $r.Connectivity.Proxy)" }
Get-Case 'IStart-ArcTroubleshooter' { $r = Start-ArcTroubleshooter -ServerName 'SRV1' -OutputPath (Get-Folder 'ti') -ErrorAction Ignore -WarningAction SilentlyContinue; $state = @($r.Components)[0].Data; "state error=$(Get-Error $state) proxy=$(Get-Null $state.Network['Proxy'])" }
$null = Test-Transcribing
Reset-Stub; $global:Stub.Remote = $false
Get-Case 'ITest-Connectivity' { $r = Test-Connectivity -ServerName 'SRV1' -Endpoints $one -DetailedOutput -ErrorAction Ignore -WarningAction SilentlyContinue; "$($r.OverallStatus) ip=$(Get-Null $r.NetworkDetails['IPConfiguration'])" }

# L: the loader. Last, because each import replaces the module.
foreach ($folder in 'utils', 'core', 'AI') {
    $broken = [System.IO.Path]::Combine($Work, "broken-$folder", 'Powershell')
    $Error.Clear()
    try { Import-Module ([System.IO.Path]::Combine($broken, 'AzureArcFramework.psd1')) -Force -WarningAction SilentlyContinue 2>$null } catch { $null = $_ }
    $file = [System.IO.Path]::Combine($broken, $folder, 'Broken.ps1')
    Out-Case "L$folder" (@($Error | ForEach-Object { [string]$_ } | Where-Object { $_.StartsWith("Failed to import script '$file': ") -and $_ -match "Missing closing '}'" }).Count)
}
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $zone = if ($env:GITHUB_ACTIONS -eq 'true') { [string](tzutil.exe /g) } else { $null }
        try {
            if ($zone) { tzutil.exe /s 'South Africa Standard Time' }
            $both = Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{ Source = $source; Work = $work }
        }
        finally { if ($zone) { tzutil.exe /s $zone } }
        foreach ($run in $both) { $script:Runs[$run.Shell] = $run }

        # Fails the row unless the child reported the shell the row names.
        function Get-Text {
            param([string]$Edition, [string]$Major, [string]$Name)
            $run = $script:Runs[$Edition]
            $run.Edition | Should -BeExactly $Edition
            ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
            $cases = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
            $cases[0].Text
        }
    }

    It 'S1 names the category with the most log lines in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'S1' | Should -BeExactly 'Network;'
        Get-Text $Edition $Major 'S1last' | Should -BeExactly 'Network;'
    }

    It 'S2 names the first category by name on a tie in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'S2' | Should -BeExactly 'Network;'
        Get-Text $Edition $Major 'S2last' | Should -BeExactly 'Network;'
    }

    It 'C1 Test-Connectivity succeeds with a ping reply that has <Reply> in <Edition>' -ForEach $pingCases {
        Get-Text $Edition $Major "C1$Reply" | Should -BeExactly "Success;ping=$Time,10.0.0.1,String;TCP=True,,;SSL=True,Tls12,"
    }

    It 'C2 Test-Connectivity keeps the message of a TLS failure in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'C2' | Should -BeExactly 'Failed;ping=12,10.0.0.1,String;TCP=True,,;SSL=False,,handshake refused'
    }

    It 'C3 Test-Connectivity reports a failed endpoint with its ping time in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'C3' | Should -BeExactly 'Failed;ping=12,10.0.0.1,String;TCP=False,7,'
    }

    It 'C4 Test-Connectivity reports an error when the ping gets no reply in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'C4' | Should -BeExactly "Error;0;Testing connection to computer 'SRV1' failed: TimedOut"
    }

    It 'N1 Test-ArcConnectivity succeeds with a ping reply that has <Reply> in <Edition>' -ForEach $pingCases {
        Get-Text $Edition $Major "N1$Reply" | Should -BeExactly "Success;;ping=$Time,10.0.0.1,String;rtt=;"
    }

    It 'N2 Test-ArcConnectivity recommends for one failed endpoint in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N2' | Should -BeExactly 'Failed;;ping=12,10.0.0.1,String;rtt=,7;TCP Connectivity:1'
    }

    It 'N3 Test-ArcConnectivity recommends when all endpoints and the proxy and TLS reads fail in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N3' | Should -BeExactly 'Failed;;ping=12,10.0.0.1,String;rtt=7;DNS Resolution:5|TCP Connectivity:5'
    }

    It 'N4 Test-ArcConnectivity recommends for one TLS failure, the proxy and TLS 1.2 in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N4' | Should -BeExactly 'Failed;;ping=12,10.0.0.1,String;rtt=,7;TCP Connectivity:1|SSL/TLS:1|Proxy Configuration|TLS Configuration'
    }

    It 'N5 Test-ArcConnectivity reports an error when the ping gets no reply in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N5' | Should -BeExactly "Error;Testing connection to computer 'SRV1' failed: TimedOut;ping=;rtt=;"
    }

    It 'N6 Test-ArcConnectivity fails when only the TLS tests fail in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N6' | Should -BeExactly 'Failed;;ssl=False;1'
    }

    It 'P1 Test-NetworkPaths reads a result without a ping reply in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P1' | Should -BeExactly 'True,;False,7;,'
    }

    It 'G1 Get-SystemState fills every section in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G1' | Should -BeExactly ';True,Running,Automatic;none;10.0.20348,2026-01-02 02:00,2025-01-02 03:00;4,1,True,3,SRV1;Agents,Hardware,Network,OS,Security,ServerName,Timestamp'
    }

    It 'G2 Get-SystemState adds the AMA service with -IncludeAMA in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G2' | Should -BeExactly ';True,Running,Automatic;True,Running,Automatic'
    }

    It 'G3 Get-SystemState reports missing agent services as not installed in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G3' | Should -BeExactly ';False,,;False,,'
    }

    It 'G4 Get-SystemState reports a failed service query as an error in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G4' | Should -BeExactly 'service boom;none;none;10.0.20348,2026-01-02 02:00,2025-01-02 03:00'
    }

    It 'G4 Get-SystemState reports a failed AMA service query as an error in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G4Ama' | Should -BeExactly 'service boom;True,Running,Automatic;none'
    }

    It 'G5 Get-SystemState sends every read to the named server in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G5' | Should -BeExactly 'remote:SRV1,service:SRV1,wmi:SRV1'
    }

    It 'G6 Get-SystemState warns that -DetailedScan adds nothing in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G6' | Should -BeExactly '0,1;True'
    }

    It 'G7 Get-FirewallStatus returns four properties of each rule in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G7' | Should -BeExactly '1:DisplayName=Azure Arc,Direction=Outbound,Action=Allow,Enabled=True'
    }

    It 'G8 Get-WindowsUpdateStatus counts installed hotfixes under that name in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'G8' | Should -BeExactly 'InstalledHotfixes,LastInstalledUpdate,LastUpdateCheck;2'
    }

    It 'G9 Get-FirewallStatus reads each profile with <Active> active in <Edition>' -ForEach $firewallCases {
        Get-Text $Edition $Major "G9$Active" | Should -BeExactly "${Sets}:True,False,False|False,True,False|False,False,True"
    }

    It 'H1 reads the age of a UTC heartbeat from the state file in <Edition>' -ForEach $shellCases {
        if ($env:GITHUB_ACTIONS -eq 'true') { Get-Text $Edition $Major 'Offset' | Should -BeExactly '120' }
        Get-Text $Edition $Major 'H1' | Should -BeExactly 'Healthy,Critical'
    }

    It 'H2 reads the age of a heartbeat from Azure in UTC, local time, text or without a date in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'H2' | Should -BeExactly 'Healthy,Critical,Healthy,Critical,Healthy,Error'
    }

    It 'H3 Get-LastHeartbeat asks the named server for the agent services in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'H3Absent' | Should -BeExactly 'NotInstalled;NotInstalled;service:SRV1'
        Get-Text $Edition $Major 'H3Fail' | Should -BeExactly 'Error;Error;service:SRV1'
    }

    It 'T1 Start-ArcRemediation returns its result with -WhatIf -ErrorAction Stop in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T1Remediation' | Should -BeExactly '1,SRV1,open=False'
    }

    It 'T1 Start-ArcTroubleshooter returns its result with -WhatIf -ErrorAction Stop in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T1Troubleshooter' | Should -BeExactly '1,SRV1,open=False'
    }

    It 'T2 Start-ArcRemediation starts and stops its transcript in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T2Remediation' | Should -BeExactly '1,SRV1,open=False,ended=True'
    }

    It 'T2 Start-ArcTroubleshooter starts and stops its transcript in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T2Troubleshooter' | Should -BeExactly '1,SRV1,open=False,ended=True'
    }

    It 'T3 -AutoRemediate restarts nothing for failed connectivity in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T3' | Should -BeExactly 'restarts=0;NotImplemented'
    }

    It 'T4 Start-ArcRemediation stops no transcript when none could start in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T4Remediation' | Should -BeExactly '1,SRV1,errors=x,Start-Transcript'
    }

    It 'T4 Start-ArcTroubleshooter stops no transcript when none could start in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T4Troubleshooter' | Should -BeExactly '1,SRV1,errors=x,Start-Transcript'
    }

    It 'I1 <Command> accepts Ignore as the error action in <Edition>' -ForEach $ignoreCases {
        Get-Text $Edition $Major "I$Command" | Should -BeExactly $Expected
    }

    It 'R1 New-ArcDeployment still refuses a value under Ignore in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'R1' | Should -BeLike 'threw: ResourceGroupName contains a double quote*'
    }

    It 'L1 a file in <Folder> that does not parse is named with the parser error in <Edition>' -ForEach $folderCases {
        Get-Text $Edition $Major "L$Folder" | Should -BeExactly '1'
    }
}

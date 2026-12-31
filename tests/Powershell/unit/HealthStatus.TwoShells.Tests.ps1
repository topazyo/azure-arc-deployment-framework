# tests/Powershell/unit/HealthStatus.TwoShells.Tests.ps1
#
# Results that must not make a broken server look healthy: the status of the
# connectivity commands when TLS fails, the troubleshooter's issue for it, the
# time of a ping without a reply, and the status of the last heartbeat. Each row
# runs in Windows PowerShell 5.1 and in PowerShell 7, in a child process with the
# module imported. Network and Azure commands are stubs in the child.
#
# The rows for the forms of a heartbeat run twice. On a GitHub Actions runner the time zone is UTC+2
# in the first run and UTC-7 in the second. No other machine's time zone is
# changed: there both runs use the local one.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    function Join-ShellCase { param([hashtable[]]$Case) foreach ($entry in $Case) { foreach ($shell in $shellCases) { $entry + $shell } } }
    $tlsCases = Join-ShellCase @(
        @{ Name = 'T1'; Expected = 'Failed'; Case = 'TLS fails on a required endpoint' }
        @{ Name = 'T2'; Expected = 'Success'; Case = 'TLS fails on an optional endpoint' }
        @{ Name = 'T3'; Expected = 'Success'; Case = 'TLS fails on no endpoint' }
        @{ Name = 'T4'; Expected = 'Success'; Case = 'a required endpoint on port 8080 has no TLS' }
        @{ Name = 'T5'; Expected = 'Failed'; Case = 'a required endpoint on port 8080 refuses TCP' }
        @{ Name = 'T6'; Expected = 'Failed'; Case = 'TLS fails on a required endpoint whose port is the text " 443"' }
    )
    $pingCases = Join-ShellCase @(foreach ($command in 'Test-Connectivity', 'Test-ArcConnectivity', 'Test-NetworkPaths') {
            @{ Command = $command; Reply = 'Success'; Sent = 7; Time = '7' }
            @{ Command = $command; Reply = 'Success'; Sent = 0; Time = '0' }
            @{ Command = $command; Reply = 'TimedOut'; Sent = 0; Time = 'null' }
            @{ Command = $command; Reply = 'DestinationHostUnreachable'; Sent = 0; Time = 'null' }
        })
    $beatCases = Join-ShellCase @(foreach ($zone in 'East', 'West') {
            foreach ($form in 'text with Z', 'text with an offset', 'text without a zone', 'a UTC date', 'a local date', 'a date without a kind', 'text in another culture') {
                @{ Zone = $zone; Form = $form }
            }
        })
    $zoneCases = Join-ShellCase @(@{ Zone = 'East'; Offset = 120 }, @{ Zone = 'West'; Offset = -420 })
    $noBeatCases = Join-ShellCase @(
        @{ Name = 'null'; Case = 'no value' }
        @{ Name = 'empty'; Case = 'empty text' }
        @{ Name = 'words'; Case = 'text that is not a date' }
    )
}

Describe 'Health status in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'health')
        $null = [System.IO.Directory]::CreateDirectory($work)

        $scenarios = @'
param([string]$Source, [string]$Work, [string]$Zone)
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$($PSVersionTable.PSEdition)-$Zone.log")
Import-Module ([System.IO.Path]::Combine($Source, 'Powershell', 'AzureArcFramework.psd1')) -Force -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework
# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) $text = try { & $Body } catch { "threw: $($_.Exception.Message)" }; [pscustomobject]@{ Name = $Name; Text = [string]$text } }

# H: heartbeats, 5 and 30 minutes old.
function global:Invoke-AzOperationalInsightsQuery { [CmdletBinding()] param([string]$WorkspaceId, [string]$Query) [pscustomobject]@{ Results = @([pscustomobject]@{ LastHeartbeat = $global:Beat }) } }
function Get-Beat { param($Value) $global:Beat = $Value; & $module { Get-DataCollectionStatus -ServerName 'SRV1' -WorkspaceId 'ws' } }
$invariant = [cultureinfo]::InvariantCulture
$forms = [ordered]@{
    'text with Z' = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $invariant) }
    'text with an offset' = { param($t) $t.AddHours(5.5).ToString("yyyy-MM-dd'T'HH:mm:ss'+05:30'", $invariant) }
    'text without a zone' = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss", $invariant) }
    'a UTC date' = { param($t) $t }
    'a local date' = { param($t) $t.ToLocalTime() }
    'a date without a kind' = { param($t) [datetime]::SpecifyKind($t, 'Unspecified') }
    'text in another culture' = { param($t) $t.ToString('MM/dd/yyyy HH:mm:ss', $invariant) }
}
Get-Case "$Zone offset" { [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes }
$thread = [System.Threading.Thread]::CurrentThread; $culture = $thread.CurrentCulture
foreach ($form in $forms.Keys) {
    Get-Case "$Zone $form" {
        # The Thai calendar reads the year 2026 as another year.
        if ($form -eq 'text in another culture') { $thread.CurrentCulture = [cultureinfo]'th-TH' }
        try { @(foreach ($age in 5, 30) { (Get-Beat (& $forms[$form] ([datetime]::UtcNow.AddMinutes(-$age)))).Status }) -join ',' } finally { $thread.CurrentCulture = $culture }
    }
}
if ($Zone -ne 'East') { return }
Get-Case 'limit' { @(foreach ($age in 9, 11) { (Get-Beat ([datetime]::UtcNow.AddMinutes(-$age))).Status }) -join ',' }
Get-Case 'null' { (Get-Beat $null).Status }
Get-Case 'empty' { (Get-Beat '').Status }
Get-Case 'words' { (Get-Beat 'not a date').Status }
# The prefix keeps the JSON between the processes from reading the text as a date.
Get-Case 'value' { "as text: $((Get-Beat '2026-01-02T03:04:05Z').LastHeartbeat)" }

# The other stubs. Reset-Stub gives a healthy server.
function Reset-Stub { $global:Stub = @{ TcpFail = @(); SslFail = @(); Reply = 'Success'; Time = 7 } }
function global:Test-Connection { [CmdletBinding()] param([string]$ComputerName, [int]$Count) [pscustomobject]@{ Address = '10.0.0.1'; ResponseTime = 12 } }
function global:Resolve-DnsName { [CmdletBinding()] param([string]$Name) [pscustomobject]@{ IPAddress = '10.0.0.2' } }
function global:Test-NetConnection {
    [CmdletBinding()] param([string]$ComputerName, [int]$Port)
    # The cmdlet pings only when the TCP connection fails.
    $failed = $global:Stub.TcpFail -contains $ComputerName
    $reply = [pscustomobject]@{ Status = [System.Net.NetworkInformation.IPStatus]$global:Stub.Reply; RoundtripTime = $global:Stub.Time }
    [pscustomobject]@{ TcpTestSucceeded = -not $failed; PingReplyDetails = $(if ($failed) { $reply }) }
}
function global:Start-Sleep { [CmdletBinding()] param([int]$Seconds, [int]$Milliseconds) }
& $module {
    function script:Test-SslConnection { param([string]$HostName, [int]$Port) if ($global:Stub.SslFail -contains $HostName) { return @{ Success = $false; Error = 'handshake refused' } }; @{ Success = $true; Protocol = 'Tls12'; Certificate = @{ Subject = 'CN=x' } } }
    function script:Get-ProxyConfiguration { param([string]$ServerName) $null }
    function script:Get-TLSConfiguration { param([string]$ServerName) $null }
}

# T: Test-Connectivity.
$endpoints = @{
    required = @{ Host = 'required.test'; Port = 443; Required = $true }
    optional = @{ Host = 'optional.test'; Port = 443; Required = $false }
    plain = @{ Host = 'plain.test'; Port = 8080; Required = $true }
    text = @{ Host = 'text.test'; Port = ' 443'; Required = $true }
}
function Get-Connectivity { Test-Connectivity -ServerName 'SRV1' -Endpoints $endpoints -WarningAction SilentlyContinue }
Reset-Stub; $global:Stub.SslFail = 'required.test'; Get-Case 'T1' { (Get-Connectivity).OverallStatus }
Reset-Stub; $global:Stub.SslFail = 'optional.test'; Get-Case 'T2' { (Get-Connectivity).OverallStatus }
Reset-Stub; Get-Case 'T3' { (Get-Connectivity).OverallStatus }
Reset-Stub; $global:Stub.SslFail = 'plain.test'; Get-Case 'T4' { (Get-Connectivity).OverallStatus }
Reset-Stub; $global:Stub.TcpFail = 'plain.test'; Get-Case 'T5' { (Get-Connectivity).OverallStatus }
Reset-Stub; $global:Stub.SslFail = 'text.test'; Get-Case 'T6' { (Get-Connectivity).OverallStatus }

# A: Test-ArcConnectivity. I: the issues that the troubleshooter makes of its result.
function Get-Arc { & $module { Test-ArcConnectivity -ServerName 'SRV1' } }
function Get-ArcText { $r = Get-Arc; "$($r.Status);$($r.Success);$(@($r.Recommendations | Where-Object { $_ } | ForEach-Object { "$($_.Issue)=$($_.Endpoints)" }) -join '|')" }
function Get-Issue {
    $diagnostics = @{ ArcStatus = @{ ServiceStatus = 'Running' }; Connectivity = @{ Arc = Get-Arc } }
    $r = & $module { param($d) Invoke-TroubleshootingAnalysis -Data @(@{ Phase = 'ArcDiagnostics'; Data = $d }) } $diagnostics
    @($r.Issues | ForEach-Object { "$($_.Type),$($_.Component),$($_.Severity),$($_.Description),$($_.Details)" } | Sort-Object) -join '|'
}
Reset-Stub; Get-Case 'A0' { Get-ArcText }; Get-Case 'I0' { "none$(Get-Issue)" }
$global:Stub.SslFail = 'management.azure.com'; Get-Case 'A1' { Get-ArcText }; Get-Case 'I1' { Get-Issue }
$global:Stub.TcpFail = 'login.microsoftonline.com'; Get-Case 'I2' { Get-Issue }

# P: the ping time when TCP fails. A reply in under 1 ms has the time 0, as a ping without a reply does.
foreach ($ping in @('Success', 7), @('Success', 0), @('TimedOut', 0), @('DestinationHostUnreachable', 0)) {
    Reset-Stub; $global:Stub.Reply = $ping[0]; $global:Stub.Time = $ping[1]; $reply = $ping -join ' '; $global:Stub.TcpFail = @('required.test', 'management.azure.com')
    function Get-Time { param($Time) if ($null -eq $Time) { 'null' } else { "$Time" } }
    Get-Case "Test-Connectivity $reply" { Get-Time (Get-Connectivity).EndPoints['required'].TestResults[0].ResponseTime }
    Get-Case "Test-ArcConnectivity $reply" { Get-Time (Get-Arc).Endpoints['Azure Resource Manager'].TCP.ResponseTime }
    Get-Case "Test-NetworkPaths $reply" { Get-Time @(& $module { Test-NetworkPaths -ServerName 'SRV1' } | Where-Object { $_.Target -eq 'management.azure.com' })[0].LatencyMS }
}
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        $zone = if ($env:GITHUB_ACTIONS -eq 'true') { [string](tzutil.exe /g) } else { $null }
        try {
            foreach ($run in @{ Name = 'East'; Id = 'South Africa Standard Time' }, @{ Name = 'West'; Id = 'US Mountain Standard Time' }) {
                if ($zone) { tzutil.exe /s $run.Id }
                foreach ($child in Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -Argument @{ Source = $source; Work = $work; Zone = $run.Name }) {
                    $script:Runs["$($run.Name) $($child.Shell)"] = $child
                }
            }
        }
        finally { if ($zone) { tzutil.exe /s $zone } }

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
    }

    It '<Name> Test-Connectivity reads <Expected> when <Case> in <Edition>' -ForEach $tlsCases {
        Get-Text $Edition $Major $Name | Should -BeExactly $Expected
    }

    It 'A0 Test-ArcConnectivity succeeds without a recommendation when every test passes in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'A0' | Should -BeExactly 'Success;True;'
    }

    It 'A1 Test-ArcConnectivity fails and recommends when only TLS fails in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'A1' | Should -BeExactly 'Failed;False;SSL/TLS=Azure Resource Manager'
    }

    It 'I0 the troubleshooter reports no issue when every test passes in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'I0' | Should -BeExactly 'none'
    }

    It 'I1 the troubleshooter reports one issue that names TLS when only TLS fails in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'I1' | Should -BeExactly 'Connectivity,ArcAgent,Critical,TLS connection failed to Azure Resource Manager (management.azure.com),handshake refused'
    }

    It 'I2 the troubleshooter reports a TCP failure and a TLS failure apart in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'I2' | Should -BeExactly 'Connectivity,ArcAgent,Critical,Cannot reach Azure Active Directory (login.microsoftonline.com),|Connectivity,ArcAgent,Critical,TLS connection failed to Azure Resource Manager (management.azure.com),handshake refused'
    }

    It 'P1 <Command> gives the time <Time> for a ping with the status <Reply> and the time <Sent> in <Edition>' -ForEach $pingCases {
        Get-Text $Edition $Major "$Command $Reply $Sent" | Should -BeExactly $Time
    }

    It 'H0 the heartbeat rows ran <Zone> of UTC on the runner in <Edition>' -ForEach $zoneCases {
        $expected = if ($env:GITHUB_ACTIONS -eq 'true') { $Offset } else { [System.TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalMinutes }
        Get-Text $Edition $Major "$Zone offset" $Zone | Should -BeExactly ([string]$expected)
    }

    It 'H1 a heartbeat as <Form> is active after 5 minutes and inactive after 30, <Zone> of UTC in <Edition>' -ForEach $beatCases {
        Get-Text $Edition $Major "$Zone $Form" $Zone | Should -BeExactly 'Active,Inactive'
    }

    It 'H2 <Case> as the heartbeat is inactive in <Edition>' -ForEach $noBeatCases {
        Get-Text $Edition $Major $Name | Should -BeExactly 'Inactive'
    }

    It 'H4 a heartbeat is active after 9 minutes and inactive after 11 in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'limit' | Should -BeExactly 'Active,Inactive'
    }

    It 'H3 the result keeps the heartbeat as the query returned it in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'value' | Should -BeExactly 'as text: 2026-01-02T03:04:05Z'
    }
}

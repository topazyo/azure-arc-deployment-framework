# tests/Powershell/unit/ProxyRedaction.TwoShells.Tests.ps1
#
# Proxy values are returned without the user name and password in them, in Windows
# PowerShell 5.1 and in PowerShell 7: one child process per shell, with the module
# imported. The remote script block runs in the child, as text and outside the module,
# and its arguments and result are serialized, as remoting does. netsh, the registry
# read and the network commands are global stubs. All user names and passwords are
# made up.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $shapeCases = foreach ($shape in @(
            @{ Shape = 'None'; Expected = 'null|null|False' }
            @{ Shape = 'ProxyServer'; Expected = 'a.test:80|null|False' }
            @{ Shape = 'ProxyOverride'; Expected = 'null|<local>|False' }
            @{ Shape = 'ProxyEnable'; Expected = 'null|null|True' }
            @{ Shape = 'All'; Expected = 'a.test:80|<local>|True' }
        )) { foreach ($shell in $shellCases) { $shape + $shell } }
}

Describe 'Proxy credentials in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'proxy')
        $null = [System.IO.Directory]::CreateDirectory($work)

        $scenarios = @'
param([string]$Source, [string]$Work)
$edition = $PSVersionTable.PSEdition
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, "framework-$edition.log")
Import-Module ([System.IO.Path]::Combine($Source, 'Powershell', 'AzureArcFramework.psd1')) -Force -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework

function Out-Case { param([string]$Name, [object]$Text) [pscustomobject]@{ Name = $Name; Text = [string]$Text } }
# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) try { Out-Case $Name (& $Body) } catch { Out-Case $Name "threw: $($_.Exception.Message)" } }
# The parts that no result may hold.
$parts = 'fakeuser', 'fakeone', 'faketwo'
function Test-Leak { param([string]$Text) [bool]($parts | Where-Object { $Text.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }

$direct = 'Current WinHTTP proxy settings:', '', '    Direct access (no proxy server).'
function Reset-Stub { $global:Stub = @{ WinHttp = $direct; Registry = @{ ProxyEnable = 0; ProxyServer = ''; ProxyOverride = '' }; Sent = ''; Reader = ''; Silent = $false; Ama = $null }; Set-HttpProxy '' }
function Set-HttpProxy { param([string]$Value) if ($Value) { $env:HTTP_PROXY = $Value } elseif (Microsoft.PowerShell.Management\Test-Path Env:\HTTP_PROXY) { Remove-Item Env:\HTTP_PROXY } }
function global:Copy-Remote { param($Value) [System.Management.Automation.PSSerializer]::Deserialize([System.Management.Automation.PSSerializer]::Serialize($Value, 5)) }
function global:netsh { $global:Stub.WinHttp }
function global:Get-ItemProperty { [CmdletBinding()] param([string]$Path) if ($Path -like '*Internet Settings') {
        if ($null -eq $global:Stub.Registry) { Write-Error 'Cannot find path'; return }
        [pscustomobject]($global:Stub.Registry + @{ OtherSetting = 'kept on the target' })
    } }
function global:Get-NetIPConfiguration { [pscustomobject]@{ InterfaceAlias = 'eth'; IPv4Address = '10.0.0.1'; IPv4DefaultGateway = $null; DNSServer = $null } }
function global:Get-NetFirewallRule { [pscustomobject]@{ DisplayName = 'Azure rule'; Enabled = 'True'; Direction = 'Outbound'; Action = 'Allow' } }
function global:Test-NetConnection { [CmdletBinding()] param([string]$ComputerName, [int]$Port) [pscustomobject]@{ TcpTestSucceeded = $true; PingReplyDetails = $null } }
function global:Test-Connection { [CmdletBinding()] param([string]$ComputerName, [int]$Count, [switch]$Quiet) if ($Quiet) { $true } else { [pscustomobject]@{ Address = '10.0.0.1'; ResponseTime = 1 } } }
function global:Resolve-DnsName { [CmdletBinding()] param([string]$Name) [pscustomobject]@{ IPAddress = '10.0.0.2' } }
function global:Get-CimInstance { [CmdletBinding()] param([string]$ClassName, [string]$Filter, [string]$ComputerName) }
function global:Get-WmiObject {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Class, [string]$ComputerName, [string]$Filter)
    switch ($Class) {
        'Win32_OperatingSystem' { [pscustomobject]@{ Version = '10'; BuildNumber = '1'; ServicePackMajorVersion = 0; OSArchitecture = '64-bit'; FreePhysicalMemory = 4194304
                LastBootUpTime = '20260102030000.000000+060'; InstallDate = '20250102030000.000000+000' } }
        'Win32_Processor' { [pscustomobject]@{ Name = 'cpu'; NumberOfCores = 4; LoadPercentage = 25 } }
        'Win32_ComputerSystem' { [pscustomobject]@{ TotalPhysicalMemory = 8589934592 } }
        'Win32_LogicalDisk' { [pscustomobject]@{ Size = 100; FreeSpace = 50 } }
        'Win32_NetworkAdapterConfiguration' { [pscustomobject]@{ IPEnabled = $true; Description = 'eth'; IPAddress = @('10.0.0.1'); IPSubnet = @(); DefaultIPGateway = @(); DNSServerSearchOrder = @() } }
    }
}
function global:Invoke-Command {
    [CmdletBinding()] param([string]$ComputerName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    $text = [string]$ScriptBlock
    if ($global:Stub.Silent) { return }
    # The error is the control for the row that searches the error records.
    if ($text -match 'netsh') { $global:Stub.Reader = $text; Write-Error 'stub error' -ErrorAction SilentlyContinue }
    if ($text -match 'netsh|NetIPConfiguration') {
        $arguments = @(foreach ($argument in $ArgumentList) { Copy-Remote $argument })
        $result = Copy-Remote (& ([scriptblock]::Create($text)) @arguments)
        $global:Stub.Sent += [System.Management.Automation.PSSerializer]::Serialize($result, 5)
        return $result
    }
    if ($text -match 'Azure Monitor Agent') { return $global:Stub.Ama }
    if ($text -match 'SCHANNEL') { return @{ Protocol = 'TLS 1.2'; Enabled = $true } }
}
# The admin share: only agentconfig.json exists.
function global:Test-Path {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [string]$PathType = 'Any')
    $target = "$Path$LiteralPath"
    if ($target.StartsWith('\\')) { return $target -match '\\(agentconfig\.json|Azure Connected Machine Agent)\z' }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $target -PathType $PathType
}
function global:Get-Content {
    [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [switch]$Raw, $Encoding = 'UTF8')
    if ($Path -like '\\*agentconfig.json') { return $global:AgentConfig }
    Microsoft.PowerShell.Management\Get-Content -LiteralPath "$Path$LiteralPath" -Raw:$Raw -Encoding $Encoding
}
& $module { function script:Test-SslConnection { param([string]$HostName, [int]$Port) @{ Success = $true } } }

$userInfo = @('fakeuser') + @(foreach ($c in 'x', ';', ' ', '/', '=', ':', '@', '#', '?', '%40') { "fakeuser:fakeone${c}faketwo" })
$schemes = '', 'http://', 'https://', 'socks5://', 'x+y.z-1://', '  http://'
$urls = @(foreach ($scheme in $schemes) { foreach ($info in $userInfo + "fakeuser:fakeone`nfaketwo") { @{ In = "$scheme$info@proxy.test:8080"; Out = "$scheme<redacted>@proxy.test:8080" } } })
$lists = @(foreach ($scheme in '', 'http://') { foreach ($info in $userInfo) { "$scheme$info@a.test:80"; "http=$scheme$info@a.test:80;https=b.test:81"; "http=b.test:81;https=$scheme$info@a.test:80" } })
$plainUrls = 'http://proxy.test:8080', 'proxy.test:8080', 'http://proxy.test/a;b c?d=e'
# Counts the results, and shows the first wrong one.
function Get-Verdict { param([object[]]$Pair) $bad = @($Pair | Where-Object { $_.Got -cne $_.Want }); "checked=$($Pair.Count) wrong=$($bad.Count)$(if ($bad) { " got=[$($bad[0].Got)] want=[$($bad[0].Want)]" })" }

Get-Case 'P1' { Reset-Stub; Get-Verdict @(foreach ($u in $urls) { Set-HttpProxy $u.In; @{ Got = (& $module { Get-ProxyConfiguration -ServerName 'S' }).EnvironmentProxy; Want = $u.Out } }) }
Get-Case 'P2' { Reset-Stub; Get-Verdict @(foreach ($v in $lists) { $global:Stub.Registry.ProxyServer = $v; @{ Got = (& $module { Get-ProxyConfiguration -ServerName 'S' }).WinINetProxy; Want = '<redacted>' } }) }
Get-Case 'P3' { Reset-Stub; Get-Verdict @(foreach ($v in $lists) { $global:Stub.WinHttp = 'Current WinHTTP proxy settings:', "    Proxy Server(s) :  $v", '    Bypass List     :  <local>'; @{ Got = (& $module { Get-ProxyConfiguration -ServerName 'S' }).WinHTTPProxy -join '|'; Want = 'Current WinHTTP proxy settings:|<redacted>|    Bypass List     :  <local>' } }) }
Get-Case 'P4' {
    Reset-Stub; $global:Stub.Registry = @{ ProxyEnable = 1; ProxyServer = 'http=a.test:80;https=b.test:81'; ProxyOverride = '<local>;*.contoso.test' }
    $plainLines = '', '    Proxy Server(s) :  http=a.test:80;https=b.test:81', '    Bypass List     :  <local>;*.contoso.test'; $global:Stub.WinHttp = $plainLines
    Get-Verdict @(foreach ($v in $plainUrls) {
        Set-HttpProxy $v; $r = & $module { Get-ProxyConfiguration -ServerName 'S' }
        @{ Got = "$($r.EnvironmentProxy)|$($r.WinINetProxy)|$($r.WinINetBypass)|$($r.ProxyEnabled)|$($r.WinHTTPProxy -join '~')|$(@($r.Keys | Sort-Object) -join ',')"
            Want = "$v|http=a.test:80;https=b.test:81|<local>;*.contoso.test|True|$($plainLines -join '~')|EnvironmentProxy,ProxyEnabled,WinHTTPProxy,WinINetBypass,WinINetProxy" }
    })
}
Get-Case 'P6' { Reset-Stub; Get-Verdict @(foreach ($u in $urls) { $global:Stub.Registry.AutoConfigURL = $u.In; @{ Got = (& $module { Get-NetworkConfiguration -ServerName 'S' }).ProxySettings.WinINet.AutoConfigURL; Want = $u.Out } }) }
# Without the atomic group in the pattern this takes more than 5 seconds; with it, some milliseconds.
Get-Case 'P7' { $watch = [System.Diagnostics.Stopwatch]::StartNew(); $long = ' ' * 32000 + 'http://proxy.test:8080'; $got = & $module { param($v) ConvertTo-RedactedArcConfig -InputObject $v } $long; "same=$($got -ceq $long);slow=$($watch.Elapsed.TotalSeconds -gt 3)" }
Get-Case 'P5' { Reset-Stub; $r = & $module { Get-ProxyConfiguration -ServerName 'S' }; "env=$($null -eq $r.EnvironmentProxy)" }

# N: the registry has only some of the proxy values, as on a server without a proxy.
function Get-Section {
    $all = @(& $module { Get-ProxyConfiguration -ServerName 'S' } 2>&1)
    $failed = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }); $section = @($all | Where-Object { $_ -is [hashtable] })
    if ($section.Count -ne 1) { return "sections=$($section.Count);$($failed -join '~')" }
    $values = foreach ($key in 'WinINetProxy', 'WinINetBypass', 'ProxyEnabled') { if ($null -eq $section[0][$key]) { 'null' } else { $section[0][$key] } }
    "$($values -join '|');$(@($section[0].WinHTTPProxy)[-1].Trim());$($section[0].EnvironmentProxy);errors=$($failed.Count)"
}
$every = @{ ProxyServer = 'a.test:80'; ProxyOverride = '<local>'; ProxyEnable = 1 }
foreach ($shape in @($every.Keys)) { Get-Case "N1$shape" { Reset-Stub; $global:Stub.Registry = @{ $shape = $every[$shape] }; Get-Section } }
Get-Case 'N1None' { Reset-Stub; $global:Stub.Registry = @{}; Get-Section }
Get-Case 'N1All' { Reset-Stub; $global:Stub.Registry = $every; Get-Section }
Get-Case 'N2' { Reset-Stub; $global:Stub.Registry = $null; Get-Section }
Get-Case 'N4' { Reset-Stub; $global:Stub.Silent = $true; Get-Section }

$proxy = 'http://fakeuser:fakeone@faketwo@proxy.test:8080'
$agent = [ordered]@{
    'proxy.url' = $proxy; proxyServer = 'fakeuser:fakeone@proxy.test:8080'; endpoint = 'https://fakeuser:fakeone@host.test/a'
    httpsProxy = [ordered]@{ address = 'fakeuser:fakeone@proxy.test:8080'; port = 8080 }; proxyList = @('fakeuser:fakeone@proxy.test:8080', 'b.test:81')
    'proxy.bypass' = 'Arc,ArcData'; url = 'https://host.test/a?b=c'; link = 'https://host.test/a?mail=someone@contoso.test'; contact = 'someone@contoso.test'
}
$global:AgentConfig = [ordered]@{ resourceId = '/subscriptions/s/resourceGroups/rg'; tenantId = 't'; location = 'l'; machineName = 'm'; tags = $null; agent = $agent } | ConvertTo-Json -Depth 5
function Get-AgentConfig { param([hashtable]$With = @{}) & $module { param($h) Get-ArcAgentConfig -ServerName 'S' @h } $With }
function Set-Leaky {
    Reset-Stub; Set-HttpProxy $proxy
    $global:Stub.Registry = @{ ProxyEnable = 1; ProxyServer = "http=$proxy;https=b.test:81"; ProxyOverride = '<local>'; AutoConfigURL = 'http://fakeuser:fakeone@pac.test/p.pac' }
    $global:Stub.WinHttp = 'x', "    Proxy Server(s) :  $proxy"
}
Get-Case 'N3' { Set-Leaky; $global:Stub.Registry = @{ ProxyEnable = 0 }; Get-Section }
Get-Case 'N3Server' { Set-Leaky; $global:Stub.Registry = @{ ProxyServer = "http=$proxy;https=b.test:81" }; Get-Section }
function Get-Network { param($Result) $p = $Result.NetworkConfig.ProxySettings; "$($p.WinHTTP -join '~')|$($p.WinINet.ProxyServer)|$($p.WinINet.ProxyOverride)|$($p.WinINet.ProxyEnable)|$($p.WinINet.AutoConfigURL)|$($p.Environment)" }
Get-Case 'F1' { Set-Leaky; $r = Get-AgentConfig @{ DetailLevel = 'Full' }; "$(Get-Network $r);leak=$(Test-Leak ($r | ConvertTo-Json -Depth 12 -WarningAction SilentlyContinue))" }
Get-Case 'F2' { Set-Leaky; Get-Network (Get-AgentConfig @{ DetailLevel = 'Full'; IncludeSecrets = $true }) }
Get-Case 'F3' {
    Reset-Stub; Set-HttpProxy 'proxy.test:8080'; $global:Stub.Registry = @{ ProxyEnable = 1; ProxyServer = 'proxy.test:8080'; ProxyOverride = '<local>'; AutoConfigURL = 'http://pac.test/p.pac' }
    $r = Get-AgentConfig @{ DetailLevel = 'Full' }; $n = $r.NetworkConfig
    "$(Get-Network $r);$(@($n.Keys | Sort-Object) -join ',');$(@($n.ProxySettings.WinINet.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object) -join ',')"
}
Get-Case 'F4' { Reset-Stub; $global:Stub.Registry = @{ ProxyEnable = 0 }; $r = Get-AgentConfig @{ DetailLevel = 'Full' }; @($r.NetworkConfig.ProxySettings.WinINet.PSObject.Properties | ForEach-Object { $_.Name }) -join ',' }
Get-Case 'F5' { Set-Leaky; $global:Stub.Registry = $null; $r = Get-AgentConfig @{ DetailLevel = 'Full' }; "$(if ($r.NetworkConfig) { $p = $r.NetworkConfig.ProxySettings; "$($p.WinHTTP -join '~')|$($null -eq $p.WinINet)|$($p.Environment)" } else { 'no network section' })" }
Get-Case 'F6' { Reset-Stub; $global:Stub.Silent = $true; $r = Get-AgentConfig @{ DetailLevel = 'Full' }; "network=$($null -eq $r.NetworkConfig);error=$($r.Error)" }
Get-Case 'T2' { Reset-Stub; $null = & $module { Get-ProxyConfiguration -ServerName 'S' }; $tree = [scriptblock]::Create($global:Stub.Reader).Ast; "read=$($global:Stub.Reader -match 'netsh');pipelines=$(@($tree.FindAll({ $args[0] -is [System.Management.Automation.Language.PipelineAst] -and $args[0].PipelineElements.Count -gt 1 }, $true)).Count)" }
Get-Case 'T1' { Set-Leaky; $null = & $module { Get-ProxyConfiguration -ServerName 'S' }; $null = Get-AgentConfig @{ DetailLevel = 'Full' }; "sent=$($global:Stub.Sent.Contains('proxy.test:8080'));leak=$(Test-Leak $global:Stub.Sent);other=$($global:Stub.Sent.Contains('kept on the target'))" }

function Get-Agent { param($Result) $a = $Result.ParsedConfig.AgentConfig.agent; "$($a.'proxy.url')|$($a.proxyServer)|$($a.endpoint)|$($a.httpsProxy.address)|$($a.httpsProxy.port)|$($a.proxyList -join '~')|$($a.'proxy.bypass')|$($a.url)|$($a.link)|$($a.contact)" }
Get-Case 'A1' { Reset-Stub; Get-Agent (Get-AgentConfig) }
Get-Case 'A2' { Reset-Stub; Get-Agent (Get-AgentConfig @{ IncludeSecrets = $true }) }

Get-Case 'A3' { Get-Verdict @(foreach ($u in $urls) { @{ Got = (& $module { param($v) ConvertTo-RedactedArcConfig -InputObject $v } ([pscustomobject]@{ 'proxy.url' = $u.In })).'proxy.url'; Want = $u.Out } }) }

Get-Case 'M1' {
    Reset-Stub; $global:Stub.Ama = @{ SettingsJson = '{"workspaceId":"w","proxy":{"url":"http://fakeuser:fakeone@proxy.test:8080"},"endpoint":"https://host.test/a"}' | ConvertFrom-Json; AgentJson = $null; MonitoringConfigJson = $null }
    $r = & $module { function Get-RemoteServiceStatus { [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' } }; Get-AMAConfig -ServerName 'S' -Detailed }
    $json = $r | ConvertTo-Json -Depth 8; "found=$($r.ConfigFound);leak=$(Test-Leak $json);$($r.ConfigDetails.Settings.proxy.url)|$($r.ConfigDetails.Settings.endpoint)"
}
Get-Case 'D1' {
    Set-Leaky; $Error.Clear(); $folder = [System.IO.Path]::Combine($Work, "report-$edition")
    $r = Start-ArcDiagnostics -ServerName 'S' -OutputPath $folder -WarningAction SilentlyContinue -ErrorAction SilentlyContinue
    $files = [System.IO.Directory]::GetFiles($folder); $json = [System.IO.File]::ReadAllText($files[0])
    $places = $r.Connectivity.Proxy, $r.Connectivity.Arc.ProxyConfiguration, $r.SystemState.Network.Proxy
    $log = [System.IO.File]::ReadAllText($global:AzureArcFramework_LogPath)
    "files=$($files.Count);leak=$(Test-Leak $json);log=$($log.Contains('Starting diagnostic collection')),$(Test-Leak $log);errors=$([bool]($Error -match 'stub error')),$(Test-Leak (@($Error | ForEach-Object { "$_ $($_.InvocationInfo.Line)" }) -join ' '));agent=$($json.Contains('host.test/a'));$(@($places | ForEach-Object { $_.EnvironmentProxy }) -join '|')"
}
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        foreach ($run in (Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -Argument @{ Source = $source; Work = $work })) { $script:Runs[$run.Shell] = $run }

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
        $script:Url = 'http://<redacted>@proxy.test:8080'
        $script:Network = "x~<redacted>|<redacted>|<local>|1|http://<redacted>@pac.test/p.pac|$($script:Url)"
    }

    It 'P1 HTTP_PROXY keeps only scheme, host and port in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P1' | Should -BeExactly 'checked=72 wrong=0'
    }

    It 'P2 the WinINet proxy value is hidden whole in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P2' | Should -BeExactly 'checked=66 wrong=0'
    }

    It 'P3 only the netsh line with the credentials is hidden in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P3' | Should -BeExactly 'checked=66 wrong=0'
    }

    It 'P4 values without credentials stay the same in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P4' | Should -BeExactly 'checked=3 wrong=0'
    }

    It 'P6 AutoConfigURL keeps only scheme, host and port in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P6' | Should -BeExactly 'checked=72 wrong=0'
    }

    It 'P7 a long run of spaces before a URL does not stall the redaction in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P7' | Should -BeExactly 'same=True;slow=False'
    }

    It 'P5 an HTTP_PROXY that is not set stays null in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'P5' | Should -BeExactly 'env=True'
    }

    It 'N1 a registry with <Shape> of the proxy values gives the proxy section in <Edition>' -ForEach $shapeCases {
        Get-Text $Edition $Major "N1$Shape" | Should -BeExactly "$Expected;Direct access (no proxy server).;;errors=0"
    }

    It 'N2 without the Internet Settings key there are two errors and no proxy section in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N2' | Should -BeExactly 'sections=0;Cannot find path~Failed to get proxy configuration: The Internet Settings key could not be read.'
    }

    It 'N3 the proxy section of an incomplete registry holds no credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N3' | Should -BeExactly "null|null|False;<redacted>;$($script:Url);errors=0"
        Get-Text $Edition $Major 'N3Server' | Should -BeExactly "<redacted>|null|False;<redacted>;$($script:Url);errors=0"
    }

    It 'N4 no answer from the target gives an error and no proxy section in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'N4' | Should -BeLike 'sections=0;Failed to get proxy configuration: *'
    }

    It 'F1 the network section and the parsed configuration of -DetailLevel Full hold no credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F1' | Should -BeExactly "$($script:Network);leak=False"
    }

    It 'F2 the network section is redacted with -IncludeSecrets too in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F2' | Should -BeExactly $script:Network
    }

    It 'F3 the network section without credentials stays the same, with four WinINet values in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F3' | Should -BeExactly ('Current WinHTTP proxy settings:~~    Direct access (no proxy server).|proxy.test:8080|<local>|1|http://pac.test/p.pac|proxy.test:8080;' +
            'Connectivity,FirewallRules,IPConfiguration,ProxySettings;AutoConfigURL,ProxyEnable,ProxyOverride,ProxyServer')
    }

    It 'F4 a WinINet value that the registry does not have stays absent in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F4' | Should -BeExactly 'ProxyEnable'
    }

    It 'F5 without the Internet Settings key the other proxy values are still returned in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F5' | Should -BeExactly "x~<redacted>|True|$($script:Url)"
    }

    It 'F6 no answer from the target gives no network section in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'F6' | Should -BeExactly 'network=True;error='
    }

    It 'T2 the remote read sends no proxy value through a pipeline in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T2' | Should -BeExactly 'read=True;pipelines=0'
    }

    It 'T1 what the target sends holds no credentials and no other registry value in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'T1' | Should -BeExactly 'sent=True;leak=False;other=False'
    }

    It 'A1 the parsed agent configuration holds no URL or proxy credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'A1' | Should -BeExactly ("$($script:Url)|<redacted>@proxy.test:8080|https://<redacted>@host.test/a|<redacted>@proxy.test:8080|8080|" +
            '<redacted>@proxy.test:8080~b.test:81|Arc,ArcData|https://host.test/a?b=c|https://<redacted>@contoso.test|someone@contoso.test')
    }

    It 'A2 -IncludeSecrets returns the parsed values as they are in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'A2' | Should -BeExactly ('http://fakeuser:fakeone@faketwo@proxy.test:8080|fakeuser:fakeone@proxy.test:8080|https://fakeuser:fakeone@host.test/a|fakeuser:fakeone@proxy.test:8080|8080|' +
            'fakeuser:fakeone@proxy.test:8080~b.test:81|Arc,ArcData|https://host.test/a?b=c|https://host.test/a?mail=someone@contoso.test|someone@contoso.test')
    }

    It 'A3 a proxy URL in the agent configuration keeps only scheme, host and port in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'A3' | Should -BeExactly 'checked=72 wrong=0'
    }

    It 'M1 the Azure Monitor Agent configuration holds no proxy credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'M1' | Should -BeExactly 'found=True;leak=False;http://<redacted>@proxy.test:8080|https://host.test/a'
    }

    It 'D1 the diagnostics report, the framework log and the errors hold no credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'D1' | Should -BeExactly "files=1;leak=False;log=True,False;errors=True,False;agent=True;$($script:Url)|$($script:Url)|$($script:Url)"
    }
}

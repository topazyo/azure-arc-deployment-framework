# Get-AMAConfig must not return a secret-named value from any AMA file it returns, at any depth,
# unless -IncludeSecrets is passed (PR-111). Its caller,
# Start-ArcDiagnostics, keeps only a projection of the result. The default result is searched
# whole for a per-run sentinel planted in every AMA file.
#
# Module mode: Get-AMAConfig runs under the module's StrictMode, where a dot-read of an absent
# property throws. Every remote read is mocked in the module's scope and the server name is
# under .invalid: nothing here touches the network or the host's services. The walker redacts
# in place, so each It builds its own files.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Server = 'TEST-SRV.invalid'
    $script:Redacted = '*** REDACTED ***'

    # The parsed AMA files as ConvertFrom-Json returns them, with a per-run sentinel in each
    # secret-named field and a plain sibling value beside it. Container names avoid the
    # walker's pattern (an array named 'keys' would be replaced whole, hiding the array walk).
    # config.json is not read (K9); this entry only guards a change that would return a
    # ConfigJson key.
    function script:New-AmaFile {
        param([string]$Sentinel, [switch]$NoWorkspaceId, [switch]$NoDataCollectionRules)
        $settings = [ordered]@{}
        if (-not $NoWorkspaceId) { $settings.workspaceId = 'ws-pr111' }
        $settings.workspaceKey = "$Sentinel-settings-top"
        $settings.proxy = [PSCustomObject]@{ address = 'proxy-plain'; password = "$Sentinel-settings-nested" }
        $monitoring = [ordered]@{
            region = 'monitoring-plain'
            auth = [PSCustomObject]@{ sasUri = "$Sentinel-monitoring-nested" }
        }
        if (-not $NoDataCollectionRules) {
            $monitoring.dataCollectionRules = @([PSCustomObject]@{
                    id = 'dcr-plain'; name = 'dcr'; streams = @('Microsoft-Event')
                    dataSources = [PSCustomObject]@{ kind = 'windowsEventLogs'; token = "$Sentinel-dcr" }
                })
        }
        @{
            SettingsJson = [PSCustomObject]$settings
            AgentJson = [PSCustomObject]@{
                endpoint = 'agent-plain'
                auth = [PSCustomObject]@{ clientSecret = "$Sentinel-agent-nested" }
                entries = @([PSCustomObject]@{ id = 'agent-array-plain'; token = "$Sentinel-agent-array" })
            }
            ConfigJson = [PSCustomObject]@{ mode = 'config-plain'; password = "$Sentinel-config" }
            MonitoringConfigJson = [PSCustomObject]$monitoring
        }
    }

    function script:New-Sentinel { 'AMASNTL' + [guid]::NewGuid().ToString('N') }

    function script:Invoke-AmaConfig {
        param([switch]$IncludeSecrets, [switch]$Detailed)
        InModuleScope $script:ModuleName -Parameters @{ Server = $script:Server; Raw = [bool]$IncludeSecrets; Full = [bool]$Detailed } {
            param($Server, $Raw, $Full)
            Get-AMAConfig -ServerName $Server -IncludeSecrets:$Raw -Detailed:$Full
        }
    }

    function script:Get-ErrorText {
        param($Result)
        $p = $Result.PSObject.Properties['Error']
        if ($null -eq $p) { $null } else { $p.Value }
    }
}

Describe 'Get-AMAConfig secret redaction (PR-111)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Get-RemoteServiceStatus -ModuleName $m { throw 'unmocked service read' }
        Mock Get-RemoteServiceStatus -ModuleName $m -ParameterFilter { $Name -eq 'AzureMonitorAgent' } {
            [PSCustomObject]@{ Name = 'AzureMonitorAgent'; Status = 'Running'; StartType = 'Automatic' }
        }
        Mock Invoke-Command -ModuleName $m { $script:AmaFiles }
    }

    It 'keeps the <Label> secret out of the default result' -ForEach @(
        @{ Label = 'settings.json workspaceKey'; Suffix = 'settings-top'; Plain = 'ws-pr111'
            Secret = { param($r) $r.ConfigDetails.Settings.workspaceKey } }
        @{ Label = 'settings.json nested'; Suffix = 'settings-nested'; Plain = 'proxy-plain'
            Secret = { param($r) $r.ConfigDetails.Settings.proxy.password } }
        @{ Label = 'agent.json nested'; Suffix = 'agent-nested'; Plain = 'agent-plain'
            Secret = { param($r) $r.ConfigDetails.Agent.auth.clientSecret } }
        @{ Label = 'agent.json array'; Suffix = 'agent-array'; Plain = 'agent-array-plain'
            Secret = { param($r) @($r.ConfigDetails.Agent.entries)[0].token } }
        @{ Label = 'monitoring_config.json nested'; Suffix = 'monitoring-nested'; Plain = 'monitoring-plain'
            Secret = { param($r) $r.ConfigDetails.MonitoringConfig.auth.sasUri } }
        @{ Label = 'DCR dataSources'; Suffix = 'dcr'; Plain = 'windowsEventLogs'
            Secret = { param($r) @($r.DCRs)[0].DataSources.token } }
    ) {
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s

        $r = Invoke-AmaConfig

        $json = $r | ConvertTo-Json -Depth 50
        $json | Should -Not -Match "$s-$Suffix"
        & $Secret $r | Should -BeExactly $script:Redacted
        # The file itself was returned: its plain value is still there.
        $json | Should -Match ([regex]::Escape($Plain))
        Get-ErrorText $r | Should -BeNullOrEmpty
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'returns no Error and no WorkspaceId for a settings.json without workspaceId (StrictMode)' {
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s -NoWorkspaceId

        $r = Invoke-AmaConfig

        Get-ErrorText $r | Should -BeNullOrEmpty
        $r.WorkspaceId | Should -BeNullOrEmpty
        $r.ConfigFound | Should -BeTrue
        $r.ConfigDetails.Settings.workspaceKey | Should -BeExactly $script:Redacted
        $r | ConvertTo-Json -Depth 50 | Should -Not -Match $s
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'returns no Error and no secret for a result with <Label>' -ForEach @(
        @{ Label = 'no agent.json'; Shape = { param($f) $f.AgentJson = $null }; HasAgent = $false; WorkspaceId = 'ws-pr111' }
        @{ Label = 'a null workspaceId'; Shape = { param($f) $f.SettingsJson.workspaceId = $null }; HasAgent = $true; WorkspaceId = $null }
        @{ Label = 'an empty settings.json object'; Shape = { param($f) $f.SettingsJson = [PSCustomObject]@{} }; HasAgent = $true; WorkspaceId = $null }
    ) {
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s
        & $Shape $script:AmaFiles

        $r = Invoke-AmaConfig

        Get-ErrorText $r | Should -BeNullOrEmpty
        $r.ConfigFound | Should -BeTrue
        $r.ConfigDetails.ContainsKey('Settings') | Should -BeTrue
        $r.WorkspaceId | Should -Be $WorkspaceId
        $r.ConfigDetails.ContainsKey('Agent') | Should -Be $HasAgent
        $r | ConvertTo-Json -Depth 50 | Should -Not -Match $s
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'reads WorkspaceId from settings.json' {
        $script:AmaFiles = New-AmaFile -Sentinel (New-Sentinel)

        $r = Invoke-AmaConfig

        [string]::Equals([string]$r.WorkspaceId, 'ws-pr111', [StringComparison]::Ordinal) | Should -BeTrue
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'returns the raw values with -IncludeSecrets' {
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s
        Mock ConvertTo-RedactedArcConfig -ModuleName $script:ModuleName { throw 'redaction must not run with -IncludeSecrets' }

        $r = Invoke-AmaConfig -IncludeSecrets

        Get-ErrorText $r | Should -BeNullOrEmpty
        $r.ConfigDetails.Settings.workspaceKey | Should -BeExactly "$s-settings-top"
        $r.ConfigDetails.Settings.proxy.password | Should -BeExactly "$s-settings-nested"
        $r.ConfigDetails.Agent.auth.clientSecret | Should -BeExactly "$s-agent-nested"
        @($r.ConfigDetails.Agent.entries)[0].token | Should -BeExactly "$s-agent-array"
        $r.ConfigDetails.MonitoringConfig.auth.sasUri | Should -BeExactly "$s-monitoring-nested"
        @($r.DCRs)[0].DataSources.token | Should -BeExactly "$s-dcr"
        Should -Invoke ConvertTo-RedactedArcConfig -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'returns no file content when the last redaction throws' {
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s
        # The first two calls hand their file back unredacted and the third throws: a file
        # written into the result before every redaction has returned is then visible.
        $script:RedactCalls = 0
        Mock ConvertTo-RedactedArcConfig -ModuleName $script:ModuleName {
            $script:RedactCalls++
            if ($script:RedactCalls -ge 3) { throw 'redaction failed (test)' }
            $InputObject
        }

        $r = Invoke-AmaConfig

        Get-ErrorText $r | Should -BeExactly 'redaction failed (test)'
        @($r.ConfigDetails.Keys) | Should -HaveCount 0
        @($r.DCRs) | Should -HaveCount 0
        $r | ConvertTo-Json -Depth 50 | Should -Not -Match $s
        Should -Invoke ConvertTo-RedactedArcConfig -ModuleName $script:ModuleName -Times 3 -Exactly
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'keeps every secret out of the result when monitoring_config.json has no dataCollectionRules (StrictMode)' {
        # The DCR loop still dot-reads dataCollectionRules (a found problem, not this card's):
        # the throw must leave only redacted files beside the Error.
        $s = New-Sentinel
        $script:AmaFiles = New-AmaFile -Sentinel $s -NoDataCollectionRules

        $r = Invoke-AmaConfig

        Get-ErrorText $r | Should -Match 'dataCollectionRules'
        $r.ConfigDetails.Settings.workspaceKey | Should -BeExactly $script:Redacted
        $r | ConvertTo-Json -Depth 50 | Should -Not -Match $s
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'reports a failed remote read without its message' {
        # Windows PowerShell 5.1's ConvertFrom-Json error quotes the malformed text; the mocked
        # remote call fails with that message shape on every edition. The call must also pass
        # -ErrorAction Stop, so that an error record from the remote side terminates and is
        # caught instead of being written to the caller's error stream.
        $script:FailSentinel = New-Sentinel
        Mock Invoke-Command -ModuleName $script:ModuleName { throw "Invalid JSON primitive: $($script:FailSentinel)." }

        # 2>&1 collects the error records written to the error stream, not those caught inside.
        $all = InModuleScope $script:ModuleName -Parameters @{ Server = $script:Server } {
            param($Server)
            @(Get-AMAConfig -ServerName $Server 2>&1)
        }
        $written = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $results = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })

        # The mock throws, so nothing reaches the error stream under any variant: the
        # -ErrorAction Stop filter below is what fails when the call stops passing Stop.
        $written | Should -HaveCount 0
        $results | Should -HaveCount 1
        $errorText = Get-ErrorText $results[0]
        $errorText | Should -Match '^AMA configuration files could not be read on TEST-SRV\.invalid: '
        $errorText | Should -Not -Match $script:FailSentinel
        $results[0] | ConvertTo-Json -Depth 50 | Should -Not -Match $script:FailSentinel
        Should -Invoke Write-Log -ModuleName $script:ModuleName -ParameterFilter { "$Message" -like 'Failed to retrieve AMA configuration: AMA configuration files could not be read*' } -Times 1 -Exactly
        Should -Invoke Write-Log -ModuleName $script:ModuleName -ParameterFilter { "$Message" -match $script:FailSentinel } -Times 0 -Exactly
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -ParameterFilter { $ErrorAction -eq 'Stop' } -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'keeps every secret out of a result built from deserialized remote objects' {
        $s = New-Sentinel
        # Invoke-Command -ComputerName returns deserialized objects; a PSSerializer round trip
        # builds the same shape (Deserialized.* type names, arrays as ArrayList).
        $clixml = [System.Management.Automation.PSSerializer]::Serialize((New-AmaFile -Sentinel $s), 20)
        $script:AmaFiles = [System.Management.Automation.PSSerializer]::Deserialize($clixml)
        $script:AmaFiles.SettingsJson.PSObject.TypeNames[0] | Should -BeLike 'Deserialized.*'

        $r = Invoke-AmaConfig

        $json = $r | ConvertTo-Json -Depth 50
        $json | Should -Not -Match $s
        $json | Should -Match 'agent-array-plain'
        $json | Should -Match 'windowsEventLogs'
        Get-ErrorText $r | Should -BeNullOrEmpty
        Should -Invoke Invoke-Command -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Get-RemoteServiceStatus -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    Context 'the text of the error events (PR-132)' {
        BeforeAll {
            # The host can lack the Az modules, and with them the call would reach Azure.
            InModuleScope $script:ModuleName { function script:Get-AzConnectedMachine { } }

            function script:Invoke-LogStatus {
                param([switch]$IncludeSecrets)
                InModuleScope $script:ModuleName -Parameters @{ Server = $script:Server; Raw = [bool]$IncludeSecrets } {
                    param($Server, $Raw)
                    Get-AMALogCollectionStatus -ServerName $Server -IncludeSecrets:$Raw
                }
            }
        }

        AfterAll {
            InModuleScope $script:ModuleName { Remove-Item -Path Function:script:Get-AzConnectedMachine }
        }

        BeforeEach {
            $m = $script:ModuleName
            $script:AmaFiles = New-AmaFile -Sentinel (New-Sentinel)
            $script:EventText = New-Sentinel
            $script:SentText = $null
            Mock Invoke-Command -ModuleName $m -ParameterFilter { "$ScriptBlock" -match 'CurrentControlSet|AzureMonitorAgent\.exe' } { $null }
            # The log read runs here as it runs on the target, with the arguments it was sent. What it
            # returns is kept as text, because the caller can change the objects.
            Mock Invoke-Command -ModuleName $m -ParameterFilter { "$ScriptBlock" -match 'Get-WinEvent' } {
                $sent = & $ScriptBlock @ArgumentList
                $script:SentText = $sent | ConvertTo-Json -Depth 5
                $sent
            }
            # Two files, because one has no Count under the StrictMode of the module. The target has no StrictMode.
            Mock Test-Path -ModuleName $m { $true }
            Mock Get-ChildItem -ModuleName $m { [PSCustomObject]@{ Length = 1 }; [PSCustomObject]@{ Length = 2 } }
            Mock Get-WinEvent -ModuleName $m {
                foreach ($id in 101, 102) {
                    [PSCustomObject]@{ LevelDisplayName = 'Error'; TimeCreated = [datetime]'2026-01-02'; Message = "$($script:EventText)-$id"; Id = $id }
                    [PSCustomObject]@{ LevelDisplayName = 'Warning'; TimeCreated = [datetime]'2026-01-03'; Message = "$($script:EventText)-warning"; Id = 200 }
                }
            }
        }

        It 'stays on the target by default, through <Command>' -ForEach @(
            @{ Command = 'Get-AMALogCollectionStatus'; Read = { Invoke-LogStatus } }
            @{ Command = 'Get-AMAConfig -Detailed'; Read = { (Invoke-AmaConfig -Detailed).LogCollection } }
        ) {
            $status = & $Read

            $status.RecentErrorCount | Should -Be 2
            $status.RecentErrors.Id -join ',' | Should -BeExactly '101,102'
            foreach ($entry in $status.RecentErrors) {
                (@($entry.Keys | Sort-Object) -join ',') | Should -BeExactly 'Id,TimeCreated'
                $entry.TimeCreated | Should -Be ([datetime]'2026-01-02')
            }
            $status | ConvertTo-Json -Depth 5 | Should -Not -Match $script:EventText
            $script:SentText | Should -Match '101'
            $script:SentText | Should -Not -Match $script:EventText
            Should -Invoke Get-WinEvent -ModuleName $script:ModuleName -Times 1 -Exactly
        }

        It 'is returned with -IncludeSecrets, through <Command>' -ForEach @(
            @{ Command = 'Get-AMALogCollectionStatus'; Read = { Invoke-LogStatus -IncludeSecrets } }
            @{ Command = 'Get-AMAConfig -Detailed'; Read = { (Invoke-AmaConfig -Detailed -IncludeSecrets).LogCollection } }
        ) {
            $status = & $Read

            $status.RecentErrors.Message -join ',' | Should -BeExactly "$($script:EventText)-101,$($script:EventText)-102"
            $status.RecentErrors.Id -join ',' | Should -BeExactly '101,102'
            Should -Invoke Get-WinEvent -ModuleName $script:ModuleName -Times 1 -Exactly
        }
    }
}

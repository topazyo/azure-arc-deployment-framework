# Start-ArcDiagnostics as the module runs it (PR-38): under the module's StrictMode, with the
# module's own Get-ArcAgentConfig and Get-AMAConfig (the shadow copies in Start-ArcDiagnostics.ps1
# are gone). A failing collector must become that item's @{ Status; Message } instead of ending the
# collection (AR-11), the JSON report must be written on every run, and it must not carry a secret
# planted in the agent config (AR-56, end to end with PR-36's redaction).
#
# Every collector, service query and file read is mocked in the module's scope, and the server name
# is under .invalid: nothing here touches the network or the host's services.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force

    # PowerShell 7's Get-Service has no -ComputerName, but the module's Get-ArcAgentConfig and
    # Get-AMAConfig pass it. A module-scope function with that parameter stands in for the cmdlet,
    # and Mock -ModuleName replaces it. AfterAll removes it and fails loudly if it is still there.
    InModuleScope $script:ModuleName {
        function script:Get-Service {
            [CmdletBinding()]
            param([string[]]$Name, [string[]]$ComputerName)
            throw 'Get-Service test stub: mock it.'
        }
    }

    # Start-ArcDiagnostics keeps a preset framework log path; point it into TestDrive. Save the
    # value, not the variable object: assigning the global below would change that object too.
    $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
    $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
    $script:TestLogPath = Join-Path $TestDrive 'ArcDiagnostics.Module.log'
    $global:AzureArcFramework_LogPath = $script:TestLogPath

    # ARC_DIAG_TESTDATA=1 makes Start-ArcDiagnostics return canned data (AR-67, until PR-45).
    $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
    $env:ARC_DIAG_TESTDATA = $null

    $script:Server = 'TEST-SRV.invalid'
    $script:AgentRoot = "\\$($script:Server)\c$\Program Files\Azure Connected Machine Agent"
    $script:AgentConfigPath = "$($script:AgentRoot)\config\agentconfig.json"

    # The agent config the module's Get-ArcAgentConfig reads, with a per-run sentinel in a
    # secret-named field. It carries every field Get-ArcAgentConfig's KeyInfo reads, because a
    # missing one throws under StrictMode.
    $script:Sentinel = 'SNTL' + [guid]::NewGuid().ToString('N')
    $script:AgentConfigFile = Join-Path $TestDrive 'agentconfig.json'
    [ordered]@{
        resourceId = '/subscriptions/sub-1/resourceGroups/rg-1/providers/Microsoft.HybridCompute/machines/srv'
        tenantId = 'tenant-1'
        location = 'westeurope'
        machineName = 'srv'
        tags = [ordered]@{ env = 'test' }
        authentication = [ordered]@{ clientSecret = "$($script:Sentinel)-secret" }
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:AgentConfigFile -Encoding utf8

    function script:New-OutputDirectory {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $dir
    }

    function script:Get-ReportFile {
        param([string]$Directory)
        @(Get-ChildItem -LiteralPath $Directory -Filter 'ArcDiagnostics_*.json' -File)
    }

    $m = $script:ModuleName
    Mock Write-Log -ModuleName $m { }
    Mock Write-Progress -ModuleName $m { }
    Mock Get-Service -ModuleName $m { }
    Mock Get-SystemState -ModuleName $m { @{ OS = @{ Version = '10.0.20348' } } }
    Mock Get-LastHeartbeat -ModuleName $m { [datetime]'2026-01-02T03:04:05' }
    Mock Test-ArcConnectivity -ModuleName $m { @{ Success = $true } }
    Mock Test-AMAConnectivity -ModuleName $m { @{ Success = $true } }
    Mock Get-ProxyConfiguration -ModuleName $m { @{ ProxyServer = $null } }
    Mock Test-NetworkPaths -ModuleName $m { @() }
    Mock Get-DataCollectionStatus -ModuleName $m { @{ Status = 'Active' } }
    Mock Get-DCRAssociationStatus -ModuleName $m { @{ State = 'Enabled' } }
    # The module's placeholders throw '<name> is not implemented.'; these mocks throw the same text
    # (a fresh-process run against the real placeholders is in ModuleMode.Tests.ps1).
    Mock Get-ArcAgentLogs -ModuleName $m { throw 'Get-ArcAgentLogs is not implemented.' }
    Mock Get-AMALogs -ModuleName $m { throw 'Get-AMALogs is not implemented.' }
    Mock Get-SystemLogs -ModuleName $m { throw 'Get-SystemLogs is not implemented.' }
    Mock Get-SecurityLogs -ModuleName $m { throw 'Get-SecurityLogs is not implemented.' }
    Mock Test-CertificateTrust -ModuleName $m { throw 'Test-CertificateTrust is not implemented.' }
    Mock Get-DetailedProxyConfig -ModuleName $m { throw 'Get-DetailedProxyConfig is not implemented.' }
    Mock Get-FirewallConfiguration -ModuleName $m { throw 'Get-FirewallConfiguration is not implemented.' }
    Mock Get-PerformanceMetrics -ModuleName $m { throw 'Get-PerformanceMetrics is not implemented.' }
    Mock Test-SecurityBaseline -ModuleName $m { throw 'Test-SecurityBaseline is not implemented.' }

    # The module's Get-ArcAgentConfig reads only the agent root and agentconfig.json; every other
    # UNC path under the test server does not exist, and an unexpected read fails the test.
    Mock Test-Connection -ModuleName $m { $true }
    Mock Test-Path -ModuleName $m -ParameterFilter { "$Path" -like "\\$($script:Server)\*" } {
        "$Path" -in @($script:AgentRoot, $script:AgentConfigPath)
    }
    Mock Get-Content -ModuleName $m -ParameterFilter { "$Path" -like "\\$($script:Server)\*" } {
        if ("$Path" -ne $script:AgentConfigPath) { throw "Unexpected read in test: $Path" }
        Microsoft.PowerShell.Management\Get-Content -LiteralPath $script:AgentConfigFile -Raw
    }
}

AfterAll {
    InModuleScope $script:ModuleName {
        Remove-Item -Path Function:\Get-Service
    }
    $left = InModuleScope $script:ModuleName {
        Get-Command Get-Service -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { "$($_.ScriptBlock)" -match 'test stub: mock it' }
    }
    if ($script:HadLogPath) {
        Set-Variable -Scope Global -Name AzureArcFramework_LogPath -Value $script:SavedLogPath
    }
    else {
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    }
    $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
    if ($left) { throw 'The module-scoped Get-Service test stub was not removed.' }
}

Describe 'Start-ArcDiagnostics in module mode with the Arc service absent (AR-11)' {
    BeforeAll {
        $script:OutDir = New-OutputDirectory
        $script:R = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $script:OutDir
        $script:Reports = Get-ReportFile -Directory $script:OutDir
    }

    It 'returns the report without a top-level error' {
        $script:R.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $script:R.ArcStatus.Keys | Should -Not -Contain 'Status'
        $script:R.ArcStatus.ServiceStatus | Should -BeNullOrEmpty
        @($script:R.ArcStatus.Dependencies).Count | Should -Be 0
    }

    It 'reports each unimplemented log collector as NotImplemented' {
        $script:R.Logs.Arc.Status | Should -BeExactly 'NotImplemented'
        $script:R.Logs.Arc.Message | Should -BeExactly 'Get-ArcAgentLogs is not implemented.'
        $script:R.Logs.System.Status | Should -BeExactly 'NotImplemented'
        $script:R.Logs.Security.Status | Should -BeExactly 'NotImplemented'
    }

    It 'reads the agent configuration with the module''s Get-ArcAgentConfig' {
        $config = $script:R.ArcStatus.Configuration
        $config.ServerName | Should -BeExactly $script:Server
        $config.ConfigFound | Should -BeTrue
        $config.Error | Should -BeNullOrEmpty
        $config.ParsedConfig.AgentConfig.tenantId | Should -BeExactly 'tenant-1'
    }

    It 'writes one JSON report named after the server into the output directory' {
        $script:Reports.Count | Should -Be 1
        $script:Reports[0].Name | Should -Match "^ArcDiagnostics_$([regex]::Escape($script:Server))_\d{8}_\d{6}\.json$"
        (Get-Content -LiteralPath $script:Reports[0].FullName -Raw | ConvertFrom-Json).ServerName | Should -BeExactly $script:Server
    }

    It 'keeps the secret planted in the agent config out of the exported report (AR-56)' {
        # The secret-named field was read and redacted, not skipped.
        $script:R.ArcStatus.Configuration.ParsedConfig.AgentConfig.authentication.clientSecret | Should -Not -BeNullOrEmpty
        $script:Reports.Count | Should -Be 1
        Get-Content -LiteralPath $script:Reports[0].FullName -Raw | Should -Not -Match $script:Sentinel
        $script:R | ConvertTo-Json -Depth 20 | Should -Not -Match $script:Sentinel
    }
}

Describe 'Start-ArcDiagnostics in module mode when a collector fails (AR-11)' {
    It 'records a failing section and still collects the others and writes the report' {
        Mock Get-SystemState -ModuleName $script:ModuleName { throw 'system state unreachable' }
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $out

        $r.SystemState.Status | Should -BeExactly 'Error'
        $r.SystemState.Message | Should -BeExactly 'system state unreachable'
        $r.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $r.ArcStatus.Configuration.ConfigFound | Should -BeTrue
        $r.Logs.Arc.Status | Should -BeExactly 'NotImplemented'
        (Get-ReportFile -Directory $out).Count | Should -Be 1
    }

    It 'writes the report even when the collection fails outside a collector' {
        Mock Write-Progress -ModuleName $script:ModuleName { throw 'progress display failed' }
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $out

        $r.Error.Message | Should -BeExactly 'progress display failed'
        $reports = Get-ReportFile -Directory $out
        $reports.Count | Should -Be 1
        (Get-Content -LiteralPath $reports[0].FullName -Raw | ConvertFrom-Json).Error.Message | Should -BeExactly 'progress display failed'
    }

    It 'reports a collector error that is not a missing implementation as Error' {
        Mock Get-ArcAgentLogs -ModuleName $script:ModuleName { throw 'Access to the Arc log share was denied.' }

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath (New-OutputDirectory)

        $r.Logs.Arc.Status | Should -BeExactly 'Error'
        $r.Logs.Arc.Message | Should -BeExactly 'Access to the Arc log share was denied.'
    }

    It 'records a failed service query in ArcStatus and keeps its other items' {
        Mock Get-Service -ModuleName $script:ModuleName -ParameterFilter { $Name -contains 'himds' } { throw 'Service query failed' }

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath (New-OutputDirectory)

        $r.ArcStatus.Status | Should -BeExactly 'Error'
        $r.ArcStatus.Message | Should -BeExactly 'Service query failed'
        $r.ArcStatus.Configuration.ServerName | Should -BeExactly $script:Server
        $r.ArcStatus.LastHeartbeat | Should -Be ([datetime]'2026-01-02T03:04:05')
        $r.PSObject.Properties.Name | Should -Not -Contain 'Error'
    }

    It 'reads a service object without DependentServices' {
        Mock Get-Service -ModuleName $script:ModuleName -ParameterFilter { $Name -contains 'himds' } {
            [PSCustomObject]@{ Name = 'himds'; Status = 'Running'; StartType = 'Automatic' }
        }

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath (New-OutputDirectory)

        $r.ArcStatus.Keys | Should -Not -Contain 'Status'
        $r.ArcStatus.ServiceStatus | Should -BeExactly 'Running'
        $r.ArcStatus.StartType | Should -BeExactly 'Automatic'
        @($r.ArcStatus.Dependencies).Count | Should -Be 0
    }

    It 'reads the AMA configuration with the module''s Get-AMAConfig' {
        $r = Start-ArcDiagnostics -ServerName $script:Server -WorkspaceId 'ws-test' -OutputPath (New-OutputDirectory)

        # The service is absent, so Get-AMAConfig returns its 'not installed' result.
        @($r.AMAStatus.Configuration).ServerName | Should -Contain $script:Server
        $r.AMAStatus.DataCollection.Status | Should -BeExactly 'Active'
        $r.Logs.AMA.Status | Should -BeExactly 'NotImplemented'
    }

    # Get-AMAConfig returns the AMA files with at most a top-level workspaceKey redacted, and the
    # report is written on every run: only a content-free summary may reach it.
    It 'keeps AMA configuration content out of the report (<Label>)' -ForEach @(
        @{ Label = 'full read'; WorkspaceIdInSettings = $true }
        @{ Label = 'settings without workspaceId'; WorkspaceIdInSettings = $false }
    ) {
        # Its own sentinel, so a broken Arc redaction cannot redden this row.
        $s = 'AMASNTL' + [guid]::NewGuid().ToString('N')
        Mock Get-Service -ModuleName $script:ModuleName -ParameterFilter { $Name -contains 'AzureMonitorAgent' } {
            [PSCustomObject]@{ Name = 'AzureMonitorAgent'; Status = 'Running'; StartType = 'Automatic' }
        }
        $settings = if ($WorkspaceIdInSettings) {
            [PSCustomObject]@{ workspaceId = 'ws-from-settings'; workspaceKey = "$s-workspacekey" }
        }
        else {
            [PSCustomObject]@{ workspaceKey = "$s-workspacekey" }
        }
        $script:AmaFiles = @{
            SettingsJson = $settings
            AgentJson = [PSCustomObject]@{ endpoint = "$s-agent" }
            ConfigJson = $null
            MonitoringConfigJson = [PSCustomObject]@{
                dataCollectionRules = @([PSCustomObject]@{ id = 'dcr-1'; name = 'dcr'; streams = @('s'); dataSources = [PSCustomObject]@{ token = "$s-dcr" } })
            }
        }
        Mock Invoke-Command -ModuleName $script:ModuleName { $script:AmaFiles }
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $script:Server -WorkspaceId 'ws-test' -OutputPath $out

        @($r.AMAStatus.Configuration).ServerName | Should -Contain $script:Server
        if ($WorkspaceIdInSettings) {
            # The whole Get-AMAConfig path ran, agent and monitoring files included.
            @($r.AMAStatus.Configuration).WorkspaceId | Should -Contain 'ws-from-settings'
            @($r.AMAStatus.Configuration).ConfigFound | Should -Contain $true
        }
        else {
            # Under StrictMode, Get-AMAConfig's dot-read of the missing workspaceId throws before
            # its workspaceKey redaction (review F1b), so the raw key sits in its result.
            "$(@($r.AMAStatus.Configuration).Error)" | Should -Match 'workspaceId'
        }
        $reports = Get-ReportFile -Directory $out
        $reports.Count | Should -Be 1
        Get-Content -LiteralPath $reports[0].FullName -Raw | Should -Not -Match $s
        $r | ConvertTo-Json -Depth 20 | Should -Not -Match $s
    }

    It 'records AMA, connectivity and detailed-scan failures item by item' {
        Mock Test-AMAConnectivity -ModuleName $script:ModuleName { throw 'AMA endpoint unreachable' }
        Mock Get-DCRAssociationStatus -ModuleName $script:ModuleName { throw 'DCR lookup failed' }

        $r = Start-ArcDiagnostics -ServerName $script:Server -WorkspaceId 'ws-test' -DetailedScan -OutputPath (New-OutputDirectory)

        $r.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $r.Connectivity.AMA.Status | Should -BeExactly 'Error'
        $r.Connectivity.AMA.Message | Should -BeExactly 'AMA endpoint unreachable'
        $r.Connectivity.Arc.Success | Should -BeTrue
        $r.AMAStatus.DCRStatus.Status | Should -BeExactly 'Error'
        $r.AMAStatus.DataCollection.Status | Should -BeExactly 'Active'
        $r.DetailedAnalysis.CertificateChain.Status | Should -BeExactly 'NotImplemented'
        $r.DetailedAnalysis.SecurityBaseline.Status | Should -BeExactly 'NotImplemented'
    }

    It 'still collects and writes the report when the framework log cannot be written' {
        Mock Write-Log -ModuleName $script:ModuleName { throw 'log unavailable' }
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $out 3>$null

        $r.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $r.Logs.Arc.Status | Should -BeExactly 'NotImplemented'
        (Get-ReportFile -Directory $out).Count | Should -Be 1
    }
}

Describe 'Start-ArcDiagnostics in module mode: the report file' {
    BeforeAll {
        # Crafted names would send the module's Get-ArcAgentConfig to UNC paths outside the mocks.
        Mock Get-ArcAgentConfig -ModuleName $script:ModuleName { @{ Source = 'mock-arc-config' } }
    }

    It 'turns every character outside a host name into _ in the file name (<Label>)' -ForEach @(
        @{ Label = 'separators, colon, pipe, quote, space and the Kelvin sign'; Name = "a\b/c:d|e'f " + [char]0x212A; Expected = 'a_b_c_d_e_f__' }
        @{ Label = 'parent-directory traversal'; Name = '..\..\pr38-escape'; Expected = '.._.._pr38-escape' }
    ) {
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $Name -OutputPath $out

        $r.PSObject.Properties.Name | Should -Not -Contain 'Export'
        $reports = Get-ReportFile -Directory $out
        $reports.Count | Should -Be 1
        $reports[0].Name | Should -Match "^$([regex]::Escape("ArcDiagnostics_$($Expected)_"))\d{8}_\d{6}\.json$"
        # One file and no subdirectory: no character of the name became part of the path.
        @(Get-ChildItem -LiteralPath $out -Recurse -Force).Count | Should -Be 1
    }

    It 'records a failed export in the report instead of failing the run' {
        # 300 valid characters: the file name exceeds the 255-character name limit.
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName ('a' * 300) -OutputPath $out

        $r.Export.Status | Should -BeExactly 'Error'
        $r.Export.Message | Should -Not -BeNullOrEmpty
        $r.ArcStatus.Configuration.Source | Should -BeExactly 'mock-arc-config'
        (Get-ReportFile -Directory $out).Count | Should -Be 0
    }

    It 'writes no report under -WhatIf' {
        $out = New-OutputDirectory

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $out -WhatIf

        $r.ArcStatus.Configuration.Source | Should -BeExactly 'mock-arc-config'
        (Get-ReportFile -Directory $out).Count | Should -Be 0
    }
}

Describe 'Start-ArcDiagnostics in module mode without a preset framework log path' {
    AfterEach {
        $global:AzureArcFramework_LogPath = $script:TestLogPath
    }

    It 'puts the framework log into an output directory that does not exist yet' {
        Mock Get-ArcAgentConfig -ModuleName $script:ModuleName { @{ Source = 'mock-arc-config' } }
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
        $out = Join-Path $TestDrive 'not-yet\created'

        $r = Start-ArcDiagnostics -ServerName $script:Server -OutputPath $out

        $global:AzureArcFramework_LogPath | Should -BeExactly (Join-Path $out 'ArcDiagnostics.log')
        $r.ArcStatus.Configuration.Source | Should -BeExactly 'mock-arc-config'
        (Get-ReportFile -Directory $out).Count | Should -Be 1
    }
}

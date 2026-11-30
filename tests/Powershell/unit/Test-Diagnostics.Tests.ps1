BeforeAll {
    # Every call passes -OutputPath into TestDrive: the default '.\Diagnostics' resolves
    # inside the checkout, and the main path exports its JSON report there. The framework
    # log global is preset into TestDrive so the log stays there too (unset, it defaults
    # into -OutputPath). Both globals are restored in AfterAll.
    $script:SavedFrameworkLogGlobals = @{}
    foreach ($name in 'AzureArcFramework_LogPath', 'AzureArcFramework_LogLevel') {
        $saved = Get-Variable -Scope Global -Name $name -ErrorAction SilentlyContinue
        if ($saved) { $script:SavedFrameworkLogGlobals[$name] = $saved.Value }
    }
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'ArcDiagnostics.log'

    # AR-74: run the real collection path. ARC_DIAG_TESTDATA=1 makes Start-ArcDiagnostics
    # return canned data without calling any collector (AR-67, removed from src by PR-45),
    # so clear it for this file and restore the caller's value in AfterAll.
    $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
    $env:ARC_DIAG_TESTDATA = $null

    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\core\Start-ArcDiagnostics.ps1')
    # Start-ArcDiagnostics.ps1 no longer carries its own copies of these (PR-38); load the real
    # ones so their mocks below keep the -ServerName parameter the -ParameterFilters read.
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\core\Get-ArcAgentConfig.ps1')
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\core\Get-AMAConfig.ps1')
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Write-Log.ps1')
    . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Get-RemoteServiceStatus.ps1')

    $testServer = "TestServer"
    $testWorkspaceId = "TestWorkspaceId"

    # Ensure helper commands exist for mocking
    $commandsToStub = @(
        'Get-SystemState','Get-ArcAgentConfig','Get-LastHeartbeat','Get-AMAConfig','Get-DataCollectionStatus',
        'Test-ArcConnectivity','Test-AMAConnectivity','Get-ProxyConfiguration','Test-NetworkPaths',
        'Get-ArcAgentLogs','Get-AMALogs','Get-SystemLogs','Get-SecurityLogs','Get-DCRAssociationStatus',
        'Test-CertificateTrust','Get-DetailedProxyConfig','Get-FirewallConfiguration','Get-PerformanceMetrics','Test-SecurityBaseline'
    )
    foreach ($cmd in $commandsToStub) {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
            Set-Item -Path "Function:global:$cmd" -Value ([scriptblock]::Create("throw 'Command $cmd must be mocked in unit tests.'"))
        }
    }

    # Baseline mocks for every collector, so no test queries the host's services, the
    # \\server\c$ shares or the network (overridden in contexts as needed). The values are
    # sentinels that differ from the ARC_DIAG_TESTDATA canned data, so the assertions on them
    # pass only when the collector really ran.
    Mock Get-RemoteServiceStatus { }
    Mock Get-RemoteServiceStatus -ParameterFilter { $Name -eq 'himds' } {
        [PSCustomObject]@{ Name = 'himds'; Status = 'Stopped'; StartType = 'Manual' }
    }
    Mock Get-RemoteServiceStatus -ParameterFilter { $Name -eq 'AzureMonitorAgent' } {
        [PSCustomObject]@{ Name = 'AzureMonitorAgent'; Status = 'Running'; StartType = 'Disabled' }
    }
    Mock Get-SystemState { @{ OS = @{ Version = "10.0.20348"; BuildNumber = "20348" }; Hardware = @{ CPU = @{ LoadPercentage = 37 }; Memory = @{ AvailableGB = 12 } } } }
    Mock Get-ArcAgentConfig { @{ Version = "mock-arc-config"; Settings = @{} } }
    Mock Get-LastHeartbeat { [datetime]'2026-01-02T03:04:05' }
    Mock Test-ArcConnectivity { @{ Success = $true; Source = 'mock-arc-connectivity' } }
    Mock Test-AMAConnectivity { @{ Success = $true; Source = 'mock-ama-connectivity' } }
    Mock Get-ProxyConfiguration { @{ ProxyServer = $null; ProxyPort = $null } }
    Mock Test-NetworkPaths { @() }
    Mock Get-ArcAgentLogs { @() }
    Mock Get-AMALogs { @() }
    Mock Get-SystemLogs { @() }
    Mock Get-SecurityLogs { @() }
    Mock Get-AMAConfig { @{ Version = "mock-ama-config" } }
    Mock Get-DataCollectionStatus { @{ Status = "mock-collection-status"; LastHeartbeat = [datetime]'2026-01-02T03:04:05' } }
    Mock Get-DCRAssociationStatus { @{ State = "mock-dcr-state" } }
    Mock Test-CertificateTrust { @{ Valid = $true; Source = 'mock-certificate-chain' } }
    Mock Get-DetailedProxyConfig { @{ Source = 'mock-detailed-proxy' } }
    Mock Get-FirewallConfiguration { @{ Source = 'mock-firewall' } }
    Mock Get-PerformanceMetrics { @{ Source = 'mock-performance' } }
    Mock Test-SecurityBaseline { @{ Status = 'mock-security-baseline' } }
}

AfterAll {
    foreach ($name in 'AzureArcFramework_LogPath', 'AzureArcFramework_LogLevel') {
        if ($script:SavedFrameworkLogGlobals.ContainsKey($name)) {
            Set-Variable -Scope Global -Name $name -Value $script:SavedFrameworkLogGlobals[$name]
        }
        elseif (Get-Variable -Scope Global -Name $name -ErrorAction SilentlyContinue) {
            Remove-Variable -Scope Global -Name $name
        }
    }
    $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
}

Describe 'Start-ArcDiagnostics' {
    Context 'System State Collection' {
        BeforeEach {
            Mock Get-SystemState {
                return @{
                    OS = @{
                        Version = "10.0.20348"
                        BuildNumber = "20348"
                    }
                    Hardware = @{
                        CPU = @{ LoadPercentage = 50 }
                        Memory = @{ AvailableGB = 8 }
                    }
                }
            }
        }

        It 'Should collect system state information' {
            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.SystemState | Should -Not -BeNullOrEmpty
            $result.SystemState.OS.Version | Should -Be "10.0.20348"
            $result.SystemState.Hardware.CPU.LoadPercentage | Should -Be 50
            # No -ParameterFilter: Get-SystemState may be the parameterless stub above, in
            # which case its mock binds no $ServerName.
            Should -Invoke Get-SystemState -Times 1 -Exactly
        }

        # A failing collector is recorded in its own section and the others still run (AR-11).
        It 'Should handle system state collection failures' {
            Mock Get-SystemState { throw "Collection error" }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.SystemState.Status | Should -BeExactly 'Error'
            $result.SystemState.Message | Should -BeExactly 'Collection error'
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ArcStatus.ServiceStatus | Should -Be 'Stopped'
        }
    }

    Context 'Arc Agent Status' {
        It 'Should check Arc agent service status' {
            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.ArcStatus.ServiceStatus | Should -Be "Stopped"
            $result.ArcStatus.StartType | Should -Be "Manual"
            Should -Invoke Get-RemoteServiceStatus -Times 1 -Exactly -ParameterFilter { $Name -eq 'himds' -and $ServerName -eq $testServer }
        }

        It 'Should collect Arc agent configuration' {
            Mock Get-ArcAgentConfig {
                return @{
                    Version = "mock-arc-config-2"
                    Settings = @{}
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.ArcStatus.Configuration | Should -Not -BeNullOrEmpty
            $result.ArcStatus.Configuration.Version | Should -Be "mock-arc-config-2"
            Should -Invoke Get-ArcAgentConfig -Times 1 -Exactly -ParameterFilter { $ServerName -eq $testServer }
        }

        It 'Should record the last heartbeat' {
            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.ArcStatus.LastHeartbeat | Should -Be ([datetime]'2026-01-02T03:04:05')
        }
    }

    Context 'AMA Status' {
        It 'Should check AMA service status when workspace provided' {
            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -OutputPath $TestDrive
            $result.AMAStatus.ServiceStatus | Should -Be "Running"
            $result.AMAStatus.StartType | Should -Be "Disabled"
            Should -Invoke Get-RemoteServiceStatus -Times 1 -Exactly -ParameterFilter { $Name -eq 'AzureMonitorAgent' -and $ServerName -eq $testServer }
        }

        It 'Should skip AMA status when no workspace is provided' {
            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.AMAStatus.Count | Should -Be 0
            Should -Invoke Get-RemoteServiceStatus -Times 0 -Exactly -ParameterFilter { $Name -eq 'AzureMonitorAgent' }
            Should -Invoke Get-AMAConfig -Times 0 -Exactly
            # The canned path also leaves AMAStatus empty; this proves the real path ran.
            $result.ArcStatus.ServiceStatus | Should -Be 'Stopped'
        }

        It 'Should collect AMA configuration' {
            Mock Get-AMAConfig {
                return @{
                    ServerName = 'mock-ama-server-2'
                    WorkspaceId = $testWorkspaceId
                    ConfigDetails = @{ Settings = @{ workspaceKey = 'mock-ama-content' } }
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -OutputPath $TestDrive
            $result.AMAStatus.Configuration | Should -Not -BeNullOrEmpty
            $result.AMAStatus.Configuration.WorkspaceId | Should -Be $testWorkspaceId
            # WorkspaceId alone matches the canned data; the sentinel does not.
            $result.AMAStatus.Configuration.ServerName | Should -Be 'mock-ama-server-2'
            # Only a content-free summary is kept (the report is written to disk).
            $result.AMAStatus.Configuration.PSObject.Properties.Name | Should -Not -Contain 'ConfigDetails'
            Should -Invoke Get-AMAConfig -Times 1 -Exactly -ParameterFilter { $ServerName -eq $testServer }
        }

        It 'Should check data collection status' {
            Mock Get-DataCollectionStatus {
                return @{
                    Status = "Active"
                    LastHeartbeat = [datetime]'2026-01-02T03:04:05'
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -OutputPath $TestDrive
            $result.AMAStatus.DataCollection.Status | Should -Be "Active"
            $result.AMAStatus.DataCollection.LastHeartbeat | Should -Be ([datetime]'2026-01-02T03:04:05')
            Should -Invoke Get-DataCollectionStatus -Times 1 -Exactly -ParameterFilter {
                $ServerName -eq $testServer -and $WorkspaceId -eq $testWorkspaceId
            }
        }

        It 'Should check DCR association status' {
            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -OutputPath $TestDrive
            $result.AMAStatus.DCRStatus.State | Should -Be "mock-dcr-state"
        }
    }

    Context 'Connectivity Tests' {
        It 'Should test all required endpoints' {
            Mock Test-NetworkPaths {
                return @(
                    @{
                        Endpoint = "Arc Management"
                        Success = $true
                    },
                    @{
                        Endpoint = "Log Analytics"
                        Success = $true
                    }
                )
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.Connectivity | Should -Not -BeNullOrEmpty
            $result.Connectivity.Arc.Source | Should -Be 'mock-arc-connectivity'
            @($result.Connectivity.NetworkPaths).Endpoint | Should -Be @('Arc Management', 'Log Analytics')
        }

        It 'Should include proxy configuration' {
            Mock Get-ProxyConfiguration {
                return @{
                    ProxyServer = "proxy.contoso.com"
                    ProxyPort = 8080
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.Connectivity.Proxy | Should -Not -BeNullOrEmpty
            $result.Connectivity.Proxy.ProxyServer | Should -Be "proxy.contoso.com"
            $result.Connectivity.Proxy.ProxyPort | Should -Be 8080
        }
    }

    Context 'Log Collection' {
        It 'Should collect relevant logs' {
            Mock Get-ArcAgentLogs {
                return @{
                    LastLines = @("Log entry 1", "Log entry 2")
                    ErrorCount = 0
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.Logs.Arc | Should -Not -BeNullOrEmpty
            $result.Logs.Arc.LastLines | Should -Be @("Log entry 1", "Log entry 2")
        }

        It 'Should collect AMA logs when applicable' {
            Mock Get-AMALogs {
                return @{
                    LastLines = @("AMA log 1", "AMA log 2")
                    ErrorCount = 0
                }
            }

            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -OutputPath $TestDrive
            $result.Logs.AMA | Should -Not -BeNullOrEmpty
            $result.Logs.AMA.LastLines | Should -Be @("AMA log 1", "AMA log 2")
        }
    }

    Context 'Detailed Analysis' {
        It 'Should perform detailed analysis when requested' {
            $result = Start-ArcDiagnostics -ServerName $testServer -DetailedScan -OutputPath $TestDrive
            $result.DetailedAnalysis | Should -Not -BeNullOrEmpty
            $result.DetailedAnalysis.CertificateChain.Source | Should -Be 'mock-certificate-chain'
            $result.DetailedAnalysis.SecurityBaseline.Status | Should -Be 'mock-security-baseline'
        }
    }

    Context 'Report' {
        It 'Should complete without an error and export the JSON report' {
            $reportDir = Join-Path $TestDrive 'report'
            $result = Start-ArcDiagnostics -ServerName $testServer -WorkspaceId $testWorkspaceId -DetailedScan -OutputPath $reportDir
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            @(Get-ChildItem -Path $reportDir -Filter "ArcDiagnostics_$($testServer)_*.json").Count | Should -Be 1
        }
    }

    Context 'Error Handling and Logging' {
        It 'Should log diagnostic activities' {
            Mock Write-Log { }

            Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            Should -Invoke Write-Log -ParameterFilter {
                $Level -eq 'Information' -and $Message -match 'Starting diagnostic collection'
            }
        }

        It 'Should handle and log errors appropriately' {
            Mock Write-Log { }
            Mock Get-SystemState { throw "Test error" }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'Error' -and $Message -match 'SystemState' -and $Message -match 'Test error'
            }
            $result.SystemState.Status | Should -BeExactly 'Error'
        }
    }

    # Tests tagged KnownDefect pin a defect and must fail until it is fixed (the CI
    # KnownDefect step enforces this). Each asserts only its own defect's marker, so any
    # other failure makes it pass and turns that step red instead of hiding behind the tag.
    Context 'Known defects' {
        # KnownDefect AR-67: ARC_DIAG_TESTDATA=1 makes the production function return
        # canned data. Fixed by PR-45, which must remove the tag and assert the mocked
        # collector output instead.
        It 'ignores the ARC_DIAG_TESTDATA test hook' -Tag 'KnownDefect' {
            $env:ARC_DIAG_TESTDATA = '1'
            try {
                $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            }
            finally {
                $env:ARC_DIAG_TESTDATA = $null
            }
            # 'Arc log 1' exists only in the canned data at Start-ArcDiagnostics.ps1:136.
            $result.Logs.Arc | Should -Not -Contain 'Arc log 1'
        }

    }

    # AR-11, fixed by PR-38: with the himds service absent, the service query returns nothing;
    # the Arc section used to reject that $null and abort the whole collection.
    Context 'Arc service absent' {
        It 'collects diagnostics when the himds service is absent' {
            Mock Get-RemoteServiceStatus -ParameterFilter { $Name -eq 'himds' } { }

            $result = Start-ArcDiagnostics -ServerName $testServer -OutputPath $TestDrive
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ArcStatus.Keys | Should -Not -Contain 'Status'
            $result.ArcStatus.ServiceStatus | Should -BeNullOrEmpty
            $result.ArcStatus.Configuration.Version | Should -Be 'mock-arc-config'
            $result.Connectivity.Arc.Source | Should -Be 'mock-arc-connectivity'
        }
    }
}

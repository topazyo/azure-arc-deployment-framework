# Start-ArcTroubleshooter's main path as the module runs it, under Set-StrictMode -Version Latest
# (PR-42): the drift step calls the module's own Test-ConfigurationDrift (AR-12), the AMA phase
# reuses the AMA section Start-ArcDiagnostics collected (AR-12: Start-AMADiagnostics does not
# exist), and Invoke-TroubleshootingAnalysis reads the patterns file from the module
# (.patterns.<key>, AR-50) and the shapes Get-SystemState and Start-ArcDiagnostics really return.
#
# Every collector, service, registry, firewall and audit-policy read is mocked in the module's
# scope, and the troubleshooter's server name is under .invalid: nothing here touches the network
# or the host. tests/Powershell/fixtures/drift_baseline.json is read, never written (AGENTS.md section 7).
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:Baseline = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\drift_baseline.json')).Path
    $script:Server = 'TEST-SRV.invalid'

    # Diagnostics shaped as Start-ArcDiagnostics returns them (ArcStatus from its service query,
    # Connectivity.Arc from Test-ArcConnectivity), with the Arc service and endpoint as given.
    function script:New-Diagnostics {
        param([object]$ArcServiceStatus = 'Running', [bool]$EndpointReachable = $true, [hashtable]$AMAStatus = @{})
        [PSCustomObject]@{
            ServerName = $script:Server
            SystemState = @{}
            ArcStatus = @{ ServiceStatus = $ArcServiceStatus; StartType = 'Automatic'; Dependencies = @(); Configuration = @{}; LastHeartbeat = $null }
            AMAStatus = $AMAStatus
            Connectivity = @{
                Arc = @{
                    Success = $EndpointReachable
                    Endpoints = @{
                        ResourceManager = @{
                            Url = 'management.azure.com'; Port = 443; Required = $true; Service = 'Arc'
                            DNS = @{ Success = $true }
                            TCP = @{ Success = $EndpointReachable; ResponseTime = 5; Error = if ($EndpointReachable) { $null } else { 'TCP connect timed out' } }
                            SSL = $null
                        }
                    }
                }
                AMA = $null
                Proxy = @{ ProxyServer = $null }
                NetworkPaths = @()
            }
            Logs = @{}
            DetailedAnalysis = @{}
        }
    }

    # Get-SystemState's shape (core/Get-SystemState.ps1).
    function script:New-SystemState {
        param([double]$FreeMemoryGB = 16, [double]$FreeDiskGB = 100, [string]$OSVersion = '10.0.20348')
        @{
            OS = @{ Version = $OSVersion; BuildNumber = '20348' }
            Hardware = @{
                CPU = @{ Name = 'cpu'; NumberOfCores = 4; LoadPercentage = 10 }
                Memory = @{ TotalGB = 32; FreeGB = $FreeMemoryGB }
                Disk = @{ TotalGB = 200; FreeGB = $FreeDiskGB; PercentFree = 50 }
            }
            Network = @{}
        }
    }

    function script:Get-IssueKeys {
        param($Analysis)
        @(@($Analysis.Issues) | ForEach-Object { "$($_.Type)/$($_.Component)" } | Sort-Object)
    }
}

Describe 'Test-ConfigurationDrift in module mode (AR-12)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        # -Name is [string[]]: "$Name" gives the value name (an array key would name the property System.String[]).
        Mock Get-ItemProperty -ModuleName $m { [PSCustomObject]@{ "$Name" = 1 } }
        Mock Get-Service -ModuleName $m { [PSCustomObject]@{ Name = 'himds'; Status = 'Running'; StartType = 'Automatic' } }
        Mock Get-NetFirewallRule -ModuleName $m { [PSCustomObject]@{ DisplayName = 'Azure Arc Management'; Enabled = 'True'; Direction = 'Outbound'; Action = 'Allow' } }
        Mock Get-ConfigurationDriftAuditPolicy -ModuleName $m {
            'Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting'
            'HOST,System,Process Creation,{0CCE922B-69AE-11D9-BED3-505054503030},Success,'
        }
    }

    It 'is loaded by the module as a function' {
        $command = InModuleScope $script:ModuleName { Get-Command Test-ConfigurationDrift -CommandType Function -ErrorAction SilentlyContinue }
        $command | Should -Not -BeNullOrEmpty
        $command.ScriptBlock.File | Should -Match '[\\/]core[\\/]Test-ConfigurationDrift\.ps1$'
    }

    It 'returns NotSupported for a remote server without reading the host' {
        $result = InModuleScope $script:ModuleName -Parameters @{ S = $script:Server } { param($S) Test-ConfigurationDrift -ServerName $S }
        $result.Status | Should -Be 'NotSupported'
        $result.DriftDetected | Should -BeNullOrEmpty
        @($result.DriftDetails).Count | Should -Be 0
        $result.Details | Should -Match 'local machine only'
        Should -Invoke Get-ItemProperty -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-NetFirewallRule -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-ConfigurationDriftAuditPolicy -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'is Compliant when the local machine matches every baseline check' {
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -ServerName $env:COMPUTERNAME -BaselinePath $B }
        $result.Status | Should -Be 'Compliant'
        $result.DriftDetected | Should -BeFalse
        $result.ServerName | Should -Be $env:COMPUTERNAME
        $result.Timestamp | Should -BeOfType [datetime]
        # 2 registry values, himds StartupType and State, 3 firewall properties, 1 audit policy.
        @($result.DriftDetails).Count | Should -Be 8
        @($result.DriftDetails | Where-Object Status -ne 'Compliant').Count | Should -Be 0
        Should -Invoke Get-Service -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Name -eq 'himds' }
    }

    It 'reports the drifted registry value and only that one' {
        Mock Get-ItemProperty -ModuleName $script:ModuleName -ParameterFilter { $Name -eq 'SchUseStrongCrypto' } { [PSCustomObject]@{ SchUseStrongCrypto = 0 } }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -ServerName 'localhost' -BaselinePath $B }
        $result.Status | Should -Be 'Drifted'
        $result.DriftDetected | Should -BeTrue
        $drifted = @($result.DriftDetails | Where-Object Status -eq 'Drifted')
        $drifted.Count | Should -Be 1
        $drifted[0].Category | Should -Be 'Registry'
        $drifted[0].Property | Should -Be 'SchUseStrongCrypto'
        $drifted[0].ExpectedValue | Should -Be '1'
        $drifted[0].CurrentValue | Should -Be '0'
    }

    It 'reads the service start mode from StartType' {
        Mock Get-Service -ModuleName $script:ModuleName { [PSCustomObject]@{ Name = 'himds'; Status = 'Running'; StartType = 'Manual' } }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $startup = @($result.DriftDetails | Where-Object { $_.Category -eq 'Service' -and $_.Property -eq 'StartupType' })
        $startup.Count | Should -Be 1
        $startup[0].CurrentValue | Should -Be 'Manual'
        $startup[0].Status | Should -Be 'Drifted'
    }

    It 'reads the audit setting from the Inclusion Setting column' {
        Mock Get-ConfigurationDriftAuditPolicy -ModuleName $script:ModuleName {
            'Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting'
            'HOST,System,Process Creation,{0CCE922B-69AE-11D9-BED3-505054503030},No Auditing,'
        }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $audit = @($result.DriftDetails | Where-Object Category -eq 'AuditPolicy')
        $audit.Count | Should -Be 1
        $audit[0].CurrentValue | Should -Be 'No Auditing'
        $audit[0].Status | Should -Be 'Drifted'
    }

    It 'logs through the framework log, not a file path of its own' {
        InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B } | Out-Null
        Should -Invoke Write-Log -ModuleName $script:ModuleName -ParameterFilter { $Component -eq 'Test-ConfigurationDrift' }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'INFO' -and $Message -like 'Starting the configuration drift check on *' }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'INFO' -and $Message -like 'Baseline loaded from *' }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'INFO' -and $Message -like 'Configuration drift check completed: 0 of 8 checks drifted.' }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { -not [string]::IsNullOrEmpty($LogPath) }
    }

    It 'uses the built-in checks without a baseline file' {
        $result = InModuleScope $script:ModuleName { Test-ConfigurationDrift }
        @($result.DriftDetails | ForEach-Object { "$($_.Category)/$($_.Item)/$($_.Property)=$($_.ExpectedValue)" }) | Should -Be @(
            'Registry/HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319/SchUseStrongCrypto=1'
            'Registry/HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319/SystemDefaultTlsVersions=1'
            'Registry/HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NETFramework\v4.0.30319/SchUseStrongCrypto=1'
            'Registry/HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NETFramework\v4.0.30319/SystemDefaultTlsVersions=1'
            'Service/himds/StartupType=Automatic'
            'Service/himds/State=Running'
            'Service/AzureMonitorAgent/StartupType=Automatic'
            'Service/AzureMonitorAgent/State=Running'
            'Service/GCService/StartupType=Automatic'
            'Service/GCService/State=Running'
            'Firewall/Azure Arc Management/Enabled=True'
            'Firewall/Azure Arc Management/Direction=Outbound'
            'Firewall/Azure Arc Management/Action=Allow'
            'Firewall/Azure Monitor/Enabled=True'
            'Firewall/Azure Monitor/Direction=Outbound'
            'Firewall/Azure Monitor/Action=Allow'
            'AuditPolicy/Process Creation/Setting=Success'
            'AuditPolicy/Credential Validation/Setting=Success,Failure'
        )
        Should -Invoke Get-ItemProperty -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Path -eq 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NETFramework\v4.0.30319' -and $Name -eq 'SchUseStrongCrypto' }
        Should -Invoke Get-NetFirewallRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $DisplayName -eq 'Azure Monitor' }
    }

    It 'falls back to the built-in checks when the baseline cannot be read' {
        $missing = Join-Path $TestDrive 'no-such-baseline.json'
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $missing } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        @($result.DriftDetails).Count | Should -Be 18
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Message -like 'Failed to load baseline*' -and $Level -eq 'WARNING' }
    }

    It 'skips every check family on request without reading the host' {
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } {
            param($B) Test-ConfigurationDrift -BaselinePath $B -SkipRegistryChecks -SkipServiceChecks -SkipFirewallChecks -SkipAuditPolicyChecks
        }
        $result.Status | Should -Be 'Compliant'
        @($result.DriftDetails).Count | Should -Be 0
        Should -Invoke Get-ItemProperty -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-Service -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-NetFirewallRule -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Get-ConfigurationDriftAuditPolicy -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'marks a missing service as drifted' {
        Mock Get-Service -ModuleName $script:ModuleName { }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $service = @($result.DriftDetails | Where-Object Category -eq 'Service')
        @($service | ForEach-Object { "$($_.Property)=$($_.CurrentValue)/$($_.Status)" }) | Should -Be @('StartupType=NOT_FOUND_OR_ERROR/Drifted', 'State=NOT_FOUND_OR_ERROR/Drifted')
    }

    It 'marks only that service when its service read fails' {
        Mock Get-Service -ModuleName $script:ModuleName { throw 'Access is denied' }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $result.Status | Should -Be 'Drifted'
        @($result.DriftDetails).Count | Should -Be 8
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.Property)=$($_.CurrentValue)" } | Sort-Object) |
            Should -Be @('Service/StartupType=NOT_FOUND_OR_ERROR', 'Service/State=NOT_FOUND_OR_ERROR')
    }

    It 'marks only the firewall rows when the firewall cannot be read' {
        Mock Get-NetFirewallRule -ModuleName $script:ModuleName { throw 'NetSecurity is not available' }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $result.Status | Should -Be 'Drifted'
        @($result.DriftDetails).Count | Should -Be 8
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.CurrentValue)" } | Sort-Object -Unique) |
            Should -Be @('Firewall/NOT_FOUND_OR_ERROR')
    }

    It 'marks only the registry rows when the registry cannot be read' {
        Mock Get-ItemProperty -ModuleName $script:ModuleName { throw 'Access is denied' }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $result.Status | Should -Be 'Drifted'
        @($result.DriftDetails).Count | Should -Be 8
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.Property)=$($_.CurrentValue)" } | Sort-Object) |
            Should -Be @('Registry/SchUseStrongCrypto=NOT_FOUND_OR_ERROR', 'Registry/SystemDefaultTlsVersions=NOT_FOUND_OR_ERROR')
        Should -Invoke Get-ItemProperty -ModuleName $script:ModuleName -Times 2 -Exactly
    }

    It 'marks only the audit rows and logs an error when the audit policy cannot be read' {
        Mock Get-ConfigurationDriftAuditPolicy -ModuleName $script:ModuleName { throw 'auditpol failed' }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        $result.Status | Should -Be 'Drifted'
        @($result.DriftDetails).Count | Should -Be 8
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.Item)=$($_.CurrentValue)" }) |
            Should -Be @('AuditPolicy/Process Creation=NOT_FOUND_OR_ERROR')
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'ERROR' -and $Message -eq 'Failed to read the audit policy: auditpol failed' }
    }

    It 'reports a stopped service' {
        Mock Get-Service -ModuleName $script:ModuleName { [PSCustomObject]@{ Name = 'himds'; Status = 'Stopped'; StartType = 'Automatic' } }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.Property)=$($_.CurrentValue)" }) |
            Should -Be @('Service/State=Stopped')
    }

    It 'reports a firewall rule with another action' {
        Mock Get-NetFirewallRule -ModuleName $script:ModuleName { [PSCustomObject]@{ DisplayName = 'Azure Arc Management'; Enabled = 'True'; Direction = 'Outbound'; Action = 'Block' } }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $script:Baseline } { param($B) Test-ConfigurationDrift -BaselinePath $B }
        @($result.DriftDetails | Where-Object Status -eq 'Drifted' | ForEach-Object { "$($_.Category)/$($_.Property)=$($_.CurrentValue)" }) |
            Should -Be @('Firewall/Action=Block')
    }

    It 'compares audit settings written with "and" or a comma alike' {
        $baseline = Join-Path $TestDrive 'audit-baseline.json'
        # Both spellings in the baseline: the comma form, and the "and" form auditpol itself prints
        # (also the built-in default for Credential Validation).
        '{ "auditPolicies": [ { "Name": "Process Creation", "Setting": "Success,Failure" }, { "Name": "Credential Validation", "Setting": "Success and Failure" } ] }' |
            Set-Content -LiteralPath $baseline -Encoding utf8
        Mock Get-ConfigurationDriftAuditPolicy -ModuleName $script:ModuleName {
            'Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting'
            'HOST,System,Process Creation,{0CCE922B-69AE-11D9-BED3-505054503030},Success and Failure,'
            'HOST,System,Credential Validation,{0CCE923F-69AE-11D9-BED3-505054503030},Success and Failure,'
        }
        $result = InModuleScope $script:ModuleName -Parameters @{ B = $baseline } {
            param($B) Test-ConfigurationDrift -BaselinePath $B -SkipRegistryChecks -SkipServiceChecks -SkipFirewallChecks
        }
        @($result.DriftDetails | ForEach-Object { "$($_.Item)=$($_.Status)" }) | Should -Be @('Process Creation=Compliant', 'Credential Validation=Compliant')
        $result.Status | Should -Be 'Compliant'
    }
}

Describe 'Start-ArcTroubleshooter main path in module mode (AR-12, AR-50)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { }
        Mock Stop-Transcript -ModuleName $m { }
        Mock Get-SystemState -ModuleName $m { New-SystemState }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $m { New-Diagnostics }
        Mock Test-DeploymentHealth -ModuleName $m { @{ Success = $true } }
        # Host readers behind Test-ConfigurationDrift: a remote target must not reach them (the
        # audit-policy reader is covered in the Describe above; mocking it here would make these
        # rows fail at base for a missing command instead of the defect).
        Mock Get-ItemProperty -ModuleName $m { throw 'unexpected registry read' }
        Mock Get-Service -ModuleName $m { throw 'unexpected service read' }
        Mock Get-NetFirewallRule -ModuleName $m { throw 'unexpected firewall read' }
        Push-Location $TestDrive
    }
    AfterEach {
        Pop-Location
    }

    It 'completes on a healthy server with no issues and records the drift step' {
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Status | Should -Be 'Completed'
        (@($result.Components | ForEach-Object { $_.Phase }) -join ',') | Should -Be 'SystemState,ArcDiagnostics,ConfigurationDrift'
        $drift = @($result.Components | Where-Object { $_.Phase -eq 'ConfigurationDrift' })[0].Data
        $drift.Status | Should -Be 'NotSupported'
        $result.Analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @($result.Analysis.Issues).Count | Should -Be 0
    }

    It 'reports the stopped Arc service, the unreachable endpoint and low memory and disk' {
        Mock Get-SystemState -ModuleName $script:ModuleName { New-SystemState -FreeMemoryGB 1 -FreeDiskGB 2 }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName { New-Diagnostics -ArcServiceStatus 'Stopped' -EndpointReachable $false }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        $result.Analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Get-IssueKeys $result.Analysis | Should -Be @('Connectivity/ArcAgent', 'Resource/DiskSpace', 'Resource/Memory', 'Service/ArcAgent')
        $service = @($result.Analysis.Issues | Where-Object { $_.Type -eq 'Service' })[0]
        $service.Details | Should -Be 'Stopped'
        $endpoint = @($result.Analysis.Issues | Where-Object { $_.Type -eq 'Connectivity' })[0]
        $endpoint.Description | Should -Be 'Cannot reach ResourceManager (management.azure.com)'
        $endpoint.Details | Should -Be 'TCP connect timed out'
        # Prioritised by impact score (Service 200, Connectivity 195, Memory 66, DiskSpace 60.5);
        # the issues are hashtables here, so grouping and sorting must read their keys.
        @($result.Analysis.Issues | ForEach-Object { "$($_.Type)/$($_.Component)" }) |
            Should -Be @('Service/ArcAgent', 'Connectivity/ArcAgent', 'Resource/Memory', 'Resource/DiskSpace')
        @($result.Analysis.Patterns | ForEach-Object { "$($_.PatternType)/$(if ($_.ContainsKey('Type')) { $_.Type } elseif ($_.ContainsKey('Component')) { $_.Component })" } | Sort-Object) |
            Should -Be @('CascadingFailure/', 'ComponentConcentration/ArcAgent', 'RecurringIssueType/Resource')
        @($result.Analysis.Patterns | Where-Object { $_.PatternType -eq 'RecurringIssueType' })[0].Severity | Should -Be 'Warning'
    }

    It 'reports a missing Arc service as not installed' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName { New-Diagnostics -ArcServiceStatus $null }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        Get-IssueKeys $result.Analysis | Should -Be @('Service/ArcAgent')
        @($result.Analysis.Issues)[0].Description | Should -Match 'not installed'
    }

    It 'keeps a single issue as a one-element list' {
        Mock Get-SystemState -ModuleName $script:ModuleName { New-SystemState -FreeMemoryGB 1 }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Get-IssueKeys $result.Analysis | Should -Be @('Resource/Memory')
        , $result.Analysis.Issues | Should -BeOfType [object[]]
    }

    It 'raises no issue for single values that were not collected' {
        Mock Get-SystemState -ModuleName $script:ModuleName { @{} }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            # No ServiceStatus key, and an endpoint whose TCP test reported nothing.
            [PSCustomObject]@{ ServerName = 'x'; ArcStatus = @{ Configuration = @{} }; AMAStatus = @{}
                Connectivity = @{ Arc = @{ Success = $true; Endpoints = @{ ResourceManager = @{ Url = 'management.azure.com'; TCP = @{} } } } } }
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        $result.Analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @($result.Analysis.Issues).Count | Should -Be 0
    }

    It 'reports sections their collectors could not fill instead of a healthy result' {
        Mock Get-SystemState -ModuleName $script:ModuleName {
            [PSCustomObject]@{ OS = @{}; Hardware = @{}; Network = @{}; Error = @{ Message = "The term 'Get-WmiObject' is not recognized" } }
        }
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            [PSCustomObject]@{ ServerName = 'x'; ArcStatus = @{ Status = 'Error'; Message = 'service query failed'; Configuration = @{} }; AMAStatus = @{}
                Connectivity = @{ Arc = @{ Status = 'NotImplemented'; Message = 'Test-ArcConnectivity is not implemented.' } } }
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        Get-IssueKeys $result.Analysis | Should -Be @('Diagnostics/ArcAgent', 'Diagnostics/ArcAgent', 'Diagnostics/System')
        $details = @($result.Analysis.Issues | ForEach-Object { "$($_.Description) | $($_.Details)" } | Sort-Object)
        $details | Should -Be @(
            'Arc agent service state could not be collected | Error: service query failed',
            'Arc connectivity could not be verified | NotImplemented: Test-ArcConnectivity is not implemented.',
            "System state could not be collected | The term 'Get-WmiObject' is not recognized")
    }

    It 'reports unverified connectivity when Test-ArcConnectivity failed before any endpoint' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            $diagnostics = New-Diagnostics
            # Test-ArcConnectivity's own failure shape (Test-ArcConnectivity.ps1 catch: Status
            # 'Error', the text in Error; its ping runs before the endpoint tests).
            $diagnostics.Connectivity.Arc = [PSCustomObject]@{ Status = 'Error'; Success = $false; Error = 'Ping to the server failed'; Endpoints = @{} }
            $diagnostics
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        Get-IssueKeys $result.Analysis | Should -Be @('Diagnostics/ArcAgent')
        @($result.Analysis.Issues)[0].Details | Should -Be 'Error: Ping to the server failed'
    }

    It 'reports unverified connectivity when the test failed without a status' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            $diagnostics = New-Diagnostics
            $diagnostics.Connectivity.Arc = [PSCustomObject]@{ Success = $false; Error = 'Ping to the server failed'; Endpoints = @{} }
            $diagnostics
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        Get-IssueKeys $result.Analysis | Should -Be @('Diagnostics/ArcAgent')
        @($result.Analysis.Issues)[0].Details | Should -Be 'Ping to the server failed'
    }

    It 'reports an AMA data collection status that could not be collected, not as inactive' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            New-Diagnostics -AMAStatus @{ ServiceStatus = 'Running'; DataCollection = @{ Status = 'Error'; Message = 'ServerName is not a valid host name' } }
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -WorkspaceId 'ws-1' -OutputPath $TestDrive
        Get-IssueKeys $result.Analysis | Should -Be @('Diagnostics/AMA')
        @($result.Analysis.Issues)[0].Details | Should -Be 'Error: ServerName is not a valid host name'
    }

    It 'reports an AMA data collection query that returned nothing' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            New-Diagnostics -AMAStatus @{ ServiceStatus = 'Running'; DataCollection = $null }
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -WorkspaceId 'ws-1' -OutputPath $TestDrive
        Get-IssueKeys $result.Analysis | Should -Be @('Diagnostics/AMA')
        @($result.Analysis.Issues)[0].Description | Should -Be 'AMA data collection status could not be collected'
    }

    It 'analyses the AMA section diagnostics collected when a workspace is given' {
        Mock Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName {
            New-Diagnostics -AMAStatus @{ ServiceStatus = 'Stopped'; StartType = 'Automatic'; Dependencies = @(); DataCollection = @{ Status = 'Inactive'; LastHeartbeat = $null }; DCRStatus = @{} }
        }
        $result = Start-ArcTroubleshooter -ServerName $script:Server -WorkspaceId 'ws-1' -OutputPath $TestDrive
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Status | Should -Be 'Completed'
        (@($result.Components | ForEach-Object { $_.Phase }) -join ',') | Should -Be 'SystemState,ArcDiagnostics,ConfigurationDrift,AMADiagnostics'
        @($result.Components | Where-Object { $_.Phase -eq 'AMADiagnostics' })[0].Data.DataCollection.Status | Should -Be 'Inactive'
        Get-IssueKeys $result.Analysis | Should -Be @('DataCollection/AMA', 'Service/AMA')
        Should -Invoke Invoke-ArcDiagnosticCollection -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $WorkspaceId -eq 'ws-1' }
    }

    It 'adds no AMA phase when diagnostics collected no AMA section' {
        $result = Start-ArcTroubleshooter -ServerName $script:Server -WorkspaceId 'ws-1' -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        (@($result.Components | ForEach-Object { $_.Phase }) -join ',') | Should -Be 'SystemState,ArcDiagnostics,ConfigurationDrift'
    }

    It 'reads the module''s patterns file whatever the working directory' {
        $analysis = InModuleScope $script:ModuleName {
            Mock Find-SystemStateIssues { @() }
            Mock Find-ArcAgentIssues { @() }
            Invoke-TroubleshootingAnalysis -Data @(@{ Phase = 'SystemState'; Data = @{} }, @{ Phase = 'ArcDiagnostics'; Data = @{} })
            Should -Invoke Find-SystemStateIssues -Times 1 -Exactly -ParameterFilter { $null -ne $Patterns -and $null -ne $Patterns.PSObject.Properties['resources'] }
            Should -Invoke Find-ArcAgentIssues -Times 1 -Exactly -ParameterFilter { $null -ne $Patterns -and $null -ne $Patterns.PSObject.Properties['connectivity'] }
        }
        $analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
    }

    It 'records an unreadable patterns file and still analyses the data' {
        $missing = Join-Path $TestDrive 'no-such-patterns.json'
        $analysis = InModuleScope $script:ModuleName -Parameters @{ P = $missing } {
            param($P)
            Invoke-TroubleshootingAnalysis -ConfigPath $P -Data @(
                @{ Phase = 'SystemState'; Data = @{ Hardware = @{ Memory = @{ FreeGB = 1 } } } },
                @{ Phase = 'ArcDiagnostics'; Data = @{} })
        }
        $analysis.Error | Should -Match '^Failed to load analysis patterns from '
        @($analysis.Issues | ForEach-Object { "$($_.Type)/$($_.Component)" }) | Should -Be @('Resource/Memory')
    }

    It 'falls back to the DNS error and reads an object-shaped AMA section' {
        $analysis = InModuleScope $script:ModuleName {
            Invoke-TroubleshootingAnalysis -Data @(
                @{ Phase = 'ArcDiagnostics'; Data = @{ Connectivity = @{ Arc = @{ Endpoints = @{
                    Identity = @{ Url = 'login.microsoftonline.com'; TCP = @{ Success = $false; Error = $null }; DNS = @{ Success = $false; Error = 'DNS name does not exist' } } } } } } },
                @{ Phase = 'AMADiagnostics'; Data = [PSCustomObject]@{ ServiceStatus = 'Stopped' } })
        }
        $analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        @($analysis.Issues | ForEach-Object { "$($_.Type)/$($_.Component)/$($_.Details)" } | Sort-Object) |
            Should -Be @('Connectivity/ArcAgent/DNS name does not exist', 'Service/AMA/Stopped')
    }
}

Describe 'Start-ArcTroubleshooter with the module''s Start-ArcDiagnostics (AR-12)' {
    BeforeAll {
        $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
        $env:ARC_DIAG_TESTDATA = $null
        # Start-ArcDiagnostics sets the framework log path global when none is preset: point it
        # into TestDrive and restore the saved VALUE afterwards (not the variable object).
        $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
        $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
        $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'ArcTroubleshooter.Module.log'
    }
    AfterAll {
        $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
        if ($script:HadLogPath) { $global:AzureArcFramework_LogPath = $script:SavedLogPath }
        else { Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue }
    }

    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { }
        Mock Stop-Transcript -ModuleName $m { }
        Mock Get-SystemState -ModuleName $m { New-SystemState }
        Mock Get-RemoteServiceStatus -ModuleName $m -ParameterFilter { $Name -eq 'himds' } { [PSCustomObject]@{ Name = 'himds'; Status = 'Stopped'; StartType = 'Automatic' } }
        Mock Get-RemoteServiceStatus -ModuleName $m { }
        Mock Get-ArcAgentConfig -ModuleName $m { @{ ConfigFound = $false } }
        Mock Get-LastHeartbeat -ModuleName $m { $null }
        Mock Test-ArcConnectivity -ModuleName $m { [PSCustomObject](New-Diagnostics -EndpointReachable $false).Connectivity.Arc }
        Mock Get-ProxyConfiguration -ModuleName $m { @{ ProxyServer = $null } }
        Mock Test-NetworkPaths -ModuleName $m { @() }
        Mock Get-ArcAgentLogs -ModuleName $m { throw 'Get-ArcAgentLogs is not implemented.' }
        Mock Get-SystemLogs -ModuleName $m { throw 'Get-SystemLogs is not implemented.' }
        Mock Get-SecurityLogs -ModuleName $m { throw 'Get-SecurityLogs is not implemented.' }
        Mock Test-DeploymentHealth -ModuleName $m { @{ Success = $true } }
        Mock Get-ItemProperty -ModuleName $m { throw 'unexpected registry read' }
        Mock Get-NetFirewallRule -ModuleName $m { throw 'unexpected firewall read' }
        Push-Location $TestDrive
    }
    AfterEach {
        Pop-Location
    }

    It 'finds the stopped himds service and the unreachable endpoint end to end' {
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Status | Should -Be 'Completed'
        $result.Analysis.PSObject.Properties.Name | Should -Not -Contain 'Error'
        Get-IssueKeys $result.Analysis | Should -Be @('Connectivity/ArcAgent', 'Service/ArcAgent')
        @($result.Analysis.Issues | Where-Object { $_.Type -eq 'Service' })[0].Details | Should -Be 'Stopped'
    }
}

# A remote server's service state is read from that server, never from the local machine (AR-59,
# PR-39): the module's Get-RemoteServiceStatus passes -ComputerName to Get-CimInstance. The mocks sit
# at the CIM seam; the one without a -ComputerName stands for the local machine, whose himds is
# stopped, so reading it for the remote server would report a Service issue.
Describe 'Start-ArcTroubleshooter with a remote server''s services (AR-59)' {
    BeforeAll {
        $script:SavedDiagTestData = $env:ARC_DIAG_TESTDATA
        $env:ARC_DIAG_TESTDATA = $null
        $script:HadLogPath = $null -ne (Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
        $script:SavedLogPath = if ($script:HadLogPath) { Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly } else { $null }
        $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'ArcTroubleshooter.Remote.log'
    }
    AfterAll {
        $env:ARC_DIAG_TESTDATA = $script:SavedDiagTestData
        if ($script:HadLogPath) { $global:AzureArcFramework_LogPath = $script:SavedLogPath }
        else { Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue }
    }

    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Start-Transcript -ModuleName $m { }
        Mock Stop-Transcript -ModuleName $m { }
        Mock Get-SystemState -ModuleName $m { New-SystemState }
        Mock Get-CimInstance -ModuleName $m {
            [PSCustomObject]@{ Name = 'himds'; State = 'Stopped'; StartMode = 'Auto'; DisplayName = 'local himds' }
        }
        Mock Get-CimInstance -ModuleName $m -ParameterFilter { $ComputerName -eq $script:Server } {
            [PSCustomObject]@{ Name = 'himds'; State = 'Running'; StartMode = 'Auto'; DisplayName = 'remote himds' }
        }
        Mock Get-ArcAgentConfig -ModuleName $m { @{ ConfigFound = $false } }
        Mock Get-LastHeartbeat -ModuleName $m { $null }
        Mock Test-ArcConnectivity -ModuleName $m { [PSCustomObject](New-Diagnostics).Connectivity.Arc }
        Mock Get-ProxyConfiguration -ModuleName $m { @{ ProxyServer = $null } }
        Mock Test-NetworkPaths -ModuleName $m { @() }
        Mock Get-ArcAgentLogs -ModuleName $m { throw 'Get-ArcAgentLogs is not implemented.' }
        Mock Get-SystemLogs -ModuleName $m { throw 'Get-SystemLogs is not implemented.' }
        Mock Get-SecurityLogs -ModuleName $m { throw 'Get-SecurityLogs is not implemented.' }
        Mock Test-DeploymentHealth -ModuleName $m { @{ Success = $true } }
        Mock Get-ItemProperty -ModuleName $m { throw 'unexpected registry read' }
        Mock Get-NetFirewallRule -ModuleName $m { throw 'unexpected firewall read' }
        Push-Location $TestDrive
    }
    AfterEach {
        Pop-Location
    }

    It 'reads the remote Arc service state from that server, never the local one' {
        $result = Start-ArcTroubleshooter -ServerName $script:Server -OutputPath $TestDrive
        $result.Status | Should -Be 'Completed'
        @(Get-IssueKeys $result.Analysis) | Should -Not -Contain 'Service/ArcAgent'
        @(Get-IssueKeys $result.Analysis) | Should -Not -Contain 'Diagnostics/ArcAgent'
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ComputerName -eq $script:Server -and $ClassName -eq 'Win32_Service' -and $Filter -eq "Name='himds'"
        }
        Should -Invoke Get-CimInstance -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { -not $ComputerName }
    }
}

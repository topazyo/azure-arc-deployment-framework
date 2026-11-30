# Test-DeploymentHealth in module mode, where Set-StrictMode -Version Latest applies (AR-08,
# AR-57, PR-35). Under StrictMode a dot-read of a missing key throws even on a hashtable, and
# .Count on an empty pipeline result throws, so every probe read must be null-safe and the
# failing-component count must be taken with @(...).Count. AMA probes that cannot run fail
# closed with "NotValidated: <message>".
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force

    # The module does not load Test-LogIngestion and nothing defines
    # Get-DataCollectionRuleAssociation. Give the module throwing stubs that accept the
    # -ServerName call Test-DeploymentHealth makes, so the -ValidateAMA rows can mock them;
    # AfterAll removes them. (The real monitoring/Test-LogIngestion.ps1 also requires
    # -WorkspaceId, which Test-DeploymentHealth does not pass.)
    InModuleScope $script:ModuleName {
        function script:Test-LogIngestion {
            param([string]$ServerName)
            throw 'Test-LogIngestion test stub: mock it.'
        }
        function script:Get-DataCollectionRuleAssociation {
            param([string]$ServerName)
            throw 'Get-DataCollectionRuleAssociation test stub: mock it.'
        }
    }
}

AfterAll {
    InModuleScope $script:ModuleName {
        Remove-Item -Path Function:\Test-LogIngestion, Function:\Get-DataCollectionRuleAssociation
    }
    $left = InModuleScope $script:ModuleName {
        Get-Command Test-LogIngestion, Get-DataCollectionRuleAssociation -CommandType Function -ErrorAction SilentlyContinue |
            Where-Object { "$($_.ScriptBlock)" -match 'test stub: mock it' }
    }
    if ($left) { throw 'A module-scoped Test-DeploymentHealth probe stub was not removed.' }
}

Describe 'Test-DeploymentHealth in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
    }

    # AR-08, fixed by PR-35 (the KnownDefect tag moved here from ModuleMode.Tests.ps1 in PR-32).
    # The mocks return exactly what the deleted Deploy-ArcAgent.ps1 fallbacks returned.
    It 'does not fail on a missing Details property' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Connected' } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        "$($result.Error)" | Should -Not -Match "property 'Details' cannot be found"
    }

    It 'reports success when both Arc probes are healthy' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Connected'; Details = 'agent ok' } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true; Details = 'link ok' } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Success | Should -BeTrue
        @($result.Components).Count | Should -Be 2
    }

    It 'reads probe results that are objects without a Details property' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { [PSCustomObject]@{ Status = 'Connected' } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { [PSCustomObject]@{ Status = $true } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Success | Should -BeTrue
        ($result.Components | Where-Object { $_.Name -eq 'ArcAgent' }).Details | Should -BeNullOrEmpty
    }

    It 'falls back to Success when a probe result has no Status' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Success = $true } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Success | Should -BeTrue
    }

    It 'treats an empty probe result as unhealthy' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Success | Should -BeFalse
        ($result.Components | Where-Object { $_.Name -eq 'ArcAgent' }).Status | Should -BeFalse
    }

    It 'reports failure when the Arc agent is disconnected' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Disconnected'; Details = 'agent down' } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true; Details = 'link ok' } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
        $result.Success | Should -BeFalse
    }

    Context '-ValidateAMA' {
        BeforeEach {
            Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Connected'; Details = 'agent ok' } }
            Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true; Details = 'link ok' } }
            Mock Get-RemoteServiceStatus -ModuleName $script:ModuleName { [PSCustomObject]@{ Name = 'AzureMonitorAgent'; Status = 'Running' } }
            Mock Test-LogIngestion -ModuleName $script:ModuleName { @{ Status = 'Healthy'; Details = 'ingesting' } }
            Mock Get-DataCollectionRuleAssociation -ModuleName $script:ModuleName { @{ Status = 'Enabled'; Details = 'associated' } }
        }

        It 'reports success when every AMA probe is healthy' {
            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Success | Should -BeTrue
            @($result.Components.Name) | Should -Be @('ArcAgent', 'ArcConnectivity', 'AMAService', 'DataCollection', 'DCRAssociation')
        }

        It 'reports an AMA service that is not running as unhealthy' {
            Mock Get-RemoteServiceStatus -ModuleName $script:ModuleName { [PSCustomObject]@{ Name = 'AzureMonitorAgent'; Status = 'Stopped' } }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            $component = $result.Components | Where-Object { $_.Name -eq 'AMAService' }
            $component.Status | Should -BeFalse
            $component.Details | Should -Be 'Service Status: Stopped'
        }

        It 'reports log ingestion that is not healthy as unhealthy' {
            Mock Test-LogIngestion -ModuleName $script:ModuleName { @{ Status = 'Unknown'; Details = 'no data' } }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            ($result.Components | Where-Object { $_.Name -eq 'DataCollection' }).Status | Should -BeFalse
        }

        It 'reports a DCR association that is not enabled as unhealthy' {
            Mock Get-DataCollectionRuleAssociation -ModuleName $script:ModuleName { @{ Status = 'Disabled'; Details = 'detached' } }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            ($result.Components | Where-Object { $_.Name -eq 'DCRAssociation' }).Status | Should -BeFalse
        }

        It 'fails closed when the AMA service probe throws' {
            Mock Get-RemoteServiceStatus -ModuleName $script:ModuleName { throw 'service probe failed' }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            $component = $result.Components | Where-Object { $_.Name -eq 'AMAService' }
            $component.Status | Should -BeFalse
            $component.Details | Should -Be 'NotValidated: service probe failed'
        }

        It 'fails closed when the log ingestion probe throws' {
            Mock Test-LogIngestion -ModuleName $script:ModuleName { throw 'ingestion probe failed' }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            $component = $result.Components | Where-Object { $_.Name -eq 'DataCollection' }
            $component.Status | Should -BeFalse
            $component.Details | Should -Be 'NotValidated: ingestion probe failed'
        }

        It 'fails closed when the DCR association probe throws' {
            Mock Get-DataCollectionRuleAssociation -ModuleName $script:ModuleName { throw 'dcr probe failed' }

            $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid' -ValidateAMA
            $result.Success | Should -BeFalse
            $component = $result.Components | Where-Object { $_.Name -eq 'DCRAssociation' }
            $component.Status | Should -BeFalse
            $component.Details | Should -Be 'NotValidated: dcr probe failed'
        }
    }
}

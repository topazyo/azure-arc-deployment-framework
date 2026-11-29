# Test-DeploymentHealth in module mode. PR-35 (AR-08, AR-57) extends this file.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
}

Describe 'Test-DeploymentHealth in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
    }

    # KnownDefect AR-08: under the module's StrictMode, Test-DeploymentHealth reads a
    # 'Details' property that the probe results need not carry (Test-DeploymentHealth.ps1:48,58).
    # Fixed by PR-35, which must remove the tag. Moved here from ModuleMode.Tests.ps1 by
    # PR-32: the unmocked probes now fail closed before the read. The mocks return exactly
    # what the deleted Deploy-ArcAgent.ps1 fallbacks returned.
    It 'does not fail on a missing Details property' -Tag 'KnownDefect' {
        Mock Get-ArcAgentStatus -ModuleName $script:ModuleName { @{ Status = 'Connected' } }
        Mock Test-ArcConnection -ModuleName $script:ModuleName { @{ Success = $true; Status = $true } }

        $result = Test-DeploymentHealth -ServerName 'TEST-SRV.invalid'
        "$($result.Error)" | Should -Not -Match "property 'Details' cannot be found"
    }
}

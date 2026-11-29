# Deploy-ArcAgent in module mode (AR-05, PR-32). Deploy-ArcAgent.ps1 used to define
# canned-success fallbacks for the Arc install, backup and restore, so an unmocked
# deployment reported Status 'Success' without installing anything. The module's
# not-implemented stubs now apply. PR-34 extends this file (AR-07, AR-115).
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force

    # Deploy-ArcAgent sets the framework log path to %TEMP% when it is unset; point it
    # into TestDrive for this file and restore the caller's value in AfterAll.
    $script:SavedLogPath = Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'DeployArcAgent.log'
}

AfterAll {
    if ($script:SavedLogPath) {
        Set-Variable -Scope Global -Name AzureArcFramework_LogPath -Value $script:SavedLogPath.Value
    }
    else {
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    }
}

Describe 'Deploy-ArcAgent in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { @{ Success = $true; Checks = @() } }
        Mock Test-DeploymentHealth -ModuleName $script:ModuleName { @{ Success = $true } }
        Mock Backup-ArcConfiguration -ModuleName $script:ModuleName { @{ Path = 'backup-path' } }
        Mock Restore-ArcConfiguration -ModuleName $script:ModuleName { $true }
    }

    It 'fails closed because the Arc agent install is not implemented' {
        # Install-ArcAgentInternal is deliberately not mocked: the module's own stub runs.
        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' 3>$null
        $result.Status | Should -Be 'Failed'
        $result.Error | Should -Be 'Install-ArcAgentInternal is not implemented.'
        @($result.Steps.Name) | Should -Not -Contain 'ArcInstallation'
        Should -Invoke Test-DeploymentHealth -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Restore-ArcConfiguration -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'does not run the Arc agent install under -WhatIf' {
        Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $true } }

        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -WhatIf
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
        @($result.Steps.Name) | Should -Not -Contain 'ArcInstallation'
    }
}

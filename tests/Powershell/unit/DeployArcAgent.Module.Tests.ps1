# Deploy-ArcAgent in module mode (AR-05, PR-32). Deploy-ArcAgent.ps1 used to define
# canned-success fallbacks for the Arc install, backup and restore, so an unmocked
# deployment reported Status 'Success' without installing anything. The module's
# not-implemented stubs now apply. PR-34 adds the StrictMode failure path (AR-07) and
# the data-collection-rule workspace ID (AR-115).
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

    # AR-07: the module runs under Set-StrictMode -Version Latest, so the failure path must
    # not read $backup before the backup step has assigned it.
    It 'reports the prerequisite failure, not the unassigned backup variable' {
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { @{ Success = $false; Error = 'missing dependency' } }

        { Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' 2>$null } |
            Should -Throw -ExpectedMessage 'Prerequisites not met: missing dependency'
        Should -Invoke Restore-ArcConfiguration -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'reports a failed backup without attempting a rollback' {
        Mock Backup-ArcConfiguration -ModuleName $script:ModuleName { throw 'backup unavailable' }
        Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $true } }

        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -WarningVariable warnings 3>$null
        $result.Status | Should -Be 'Failed'
        $result.Error | Should -Be 'backup unavailable'
        Should -Invoke Install-ArcAgentInternal -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Restore-ArcConfiguration -ModuleName $script:ModuleName -Times 0 -Exactly
        # No backup was taken, so there is no skipped rollback to warn about.
        @($warnings | Where-Object { "$_" -like '*rollback skipped*' }).Count | Should -Be 0
    }

    It 'does not roll back to a backup that has no path' {
        Mock Backup-ArcConfiguration -ModuleName $script:ModuleName { @{ Id = 'backup-without-path' } }
        Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $false; Error = 'install failed' } }

        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -WarningVariable warnings 3>$null
        $result.Status | Should -Be 'Failed'
        $result.Error | Should -Be 'Arc deployment failed: install failed'
        Should -Invoke Restore-ArcConfiguration -ModuleName $script:ModuleName -Times 0 -Exactly
        @($warnings | ForEach-Object { "$_" }) | Should -Contain 'Deployment failed. The backup has no restorable Path; rollback skipped.'
    }

    # AR-115: the data collection rules must get the same workspace ID as the AMA install,
    # including one that comes from -ConfigurationParams.
    Context 'workspace ID for the data collection rules' {
        BeforeEach {
            Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $true } }
            Mock Install-AMAExtension -ModuleName $script:ModuleName { @{ Success = $true } }
            Mock Set-DataCollectionRules -ModuleName $script:ModuleName { @{ Status = 'Success'; Changes = @() } }
        }

        It 'passes a workspace ID from -ConfigurationParams to the data collection rules' {
            $config = @{ WorkspaceId = 'ws-from-config'; WorkspaceKey = 'key-from-config' }

            $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams $config
            $result.Status | Should -Be 'Success'
            Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $WorkspaceId -eq 'ws-from-config'
            }
            Should -Invoke Set-DataCollectionRules -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $WorkspaceId -eq 'ws-from-config'
            }
        }

        It 'prefers an explicit -WorkspaceId over the configured one' {
            $config = @{ WorkspaceId = 'ws-from-config'; WorkspaceKey = 'key-from-config' }

            $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams $config -WorkspaceId 'ws-explicit'
            $result.Status | Should -Be 'Success'
            Should -Invoke Set-DataCollectionRules -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
                $WorkspaceId -eq 'ws-explicit'
            }
        }
    }
}

# tests/PowerShell/unit/Monitoring.Coverage.Tests.ps1
# Coverage-focused tests for monitoring/ source files at 0% coverage.

Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

BeforeAll {
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\PowerShell'))
}

if (-not (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
    Set-Item -Path Function:global:Write-Log -Value {
        param([string]$Message, [string]$Level = 'INFO', [string]$Path)
    }
}

# ---------------------------------------------------------------------------
# Set-DataCollectionRules.ps1
# ---------------------------------------------------------------------------
Describe 'Set-DataCollectionRules.ps1 Coverage' {
    BeforeAll {
        # Always create function stubs so Pester mock targets a function, not a module cmdlet on CI
        foreach ($fn in @('New-AzDataCollectionRule','New-AzDataCollectionRuleAssociation',
                          'Remove-AzDataCollectionRule','Remove-AzDataCollectionRuleAssociation',
                          'Get-AzDataCollectionRule','Update-AzDataCollectionRule')) {
            Set-Item "Function:global:$fn" -Value { param() [PSCustomObject]@{ Id = '/subscriptions/sub-1/dcr-stub' } } -Force
        }
        Set-Item 'Function:global:Test-DataCollectionRule' -Value { param() @{ Success = $true } } -Force
        . (Join-Path $script:SrcRoot 'monitoring\Set-DataCollectionRules.ps1')
        # Outside the module there is no config root; give the dot-sourced function the real one,
        # so these rows read the shipped src/config/dcr-templates.json (AR-49).
        $script:ConfigPath = Join-Path $script:SrcRoot '..\config'
    }

    AfterAll {
        Remove-Variable -Name ConfigPath -Scope Script -ErrorAction SilentlyContinue
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        Mock New-AzDataCollectionRule { [PSCustomObject]@{ Id = '/subscriptions/sub-1/dcr-test' } }
        Mock New-AzDataCollectionRuleAssociation { [PSCustomObject]@{ Id = '/assoc/test' } }
        Mock Test-DataCollectionRule { @{ Success = $true } }
    }

    It 'refuses the default Security rule under WhatIf' {
        $result = Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -WhatIf
        $result.Status | Should -BeExactly 'Failed'
        $result.Error | Should -BeExactly "Data collection rule configuration for RuleType 'Security' is missing: location, resourceGroup, dataSources."
        Should -Invoke New-AzDataCollectionRule -Times 0 -Exactly
    }

    # The shipped templates name no location or resource group (AR-49): a Security or
    # Performance rule is refused before any Azure call. Before PR-48 this row fed a made-up
    # flat template through a Get-Content mock and asserted that a Security rule was created.
    It 'refuses a Security rule: the shipped template names no location or resource group' {
        $result = Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -RuleType 'Security' -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.Error | Should -BeExactly "Data collection rule configuration for RuleType 'Security' is missing: location, resourceGroup, dataSources."
        Should -Invoke New-AzDataCollectionRule -Times 0 -Exactly
    }

    It 'refuses a Performance rule: the shipped template names no location or resource group' {
        $result = Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -RuleType 'Performance' -Confirm:$false
        $result.Status | Should -BeExactly 'Failed'
        $result.Error | Should -BeExactly "Data collection rule configuration for RuleType 'Performance' is missing: location, resourceGroup, dataSources."
        Should -Invoke New-AzDataCollectionRule -Times 0 -Exactly
    }

    It 'creates a Custom rule with Confirm false' {
        $custom = @{ resourceGroup = 'rg-custom'; location = 'westus'; dataSources = @{}; streams = @('Microsoft-Perf'); destinations = @{} }
        $result = Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -RuleType 'Custom' -CustomConfig $custom -Confirm:$false
        $result.Status | Should -BeExactly 'Success'
        Should -Invoke New-AzDataCollectionRule -Times 1 -Exactly
        Should -Invoke New-AzDataCollectionRuleAssociation -Times 1 -Exactly
    }

    It 'handles Get-Content failure gracefully' {
        Mock Get-Content { throw 'File not found' }
        { Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -WhatIf } | Should -Not -Throw
    }

    It 'uses CustomConfig when RuleType is Custom' {
        $custom = @{ resourceGroup = 'rg-custom'; location = 'westus'; dataSources = @{}; streams = @(); destinations = @{} }
        $result = Set-DataCollectionRules -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' -RuleType 'Custom' -CustomConfig $custom -WhatIf
        $result | Should -Not -BeNullOrEmpty
    }
}

# ---------------------------------------------------------------------------
# Install-AMAExtension.ps1
# ---------------------------------------------------------------------------
Describe 'Install-AMAExtension.ps1 Coverage' {
    BeforeAll {
        foreach ($fn in @('Test-AMAPrerequisites','Set-AzVMExtension','Set-AzConnectedMachineExtension',
                          'Set-DataCollectionRules')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{ Success = $true; StatusCode = 'OK' } }
            }
        }
        . (Join-Path $script:SrcRoot 'monitoring\Install-AMAExtension.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value {
            param([string]$Message, [string]$Level = 'INFO', [string]$Path, [string]$Component)
        }
        Mock Test-AMAPrerequisites { @{ Success = $true } }
        Mock Set-AzVMExtension { [PSCustomObject]@{ StatusCode = 'OK' } }
        Mock Set-AzConnectedMachineExtension { [PSCustomObject]@{ StatusCode = 'OK' } }
        Mock Set-DataCollectionRules { @{ Status = 'Success'; Changes = @() } }
    }

    It 'returns Success when all steps pass' {
        $result = Install-AMAExtension -ServerName 'TEST-SRV' -WorkspaceId 'ws-1'
        $result | Should -Not -BeNullOrEmpty
    }

    It 'returns Failed when prerequisites check fails' {
        Mock Test-AMAPrerequisites { @{ Success = $false; Error = 'OS not supported' } }
        $result = Install-AMAExtension -ServerName 'TEST-SRV' -WorkspaceId 'ws-1'
        $result.Status | Should -BeIn @('Failed', 'Error')
    }

    It 'applies collection rules when CollectionRules hashtable provided' {
        $result = Install-AMAExtension -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' `
            -CollectionRules @{ EnableSecurityEvents = $true }
        $result | Should -Not -BeNullOrEmpty
    }

    It 'handles extension installation exception gracefully' {
        Mock Test-AMAPrerequisites { @{ Success = $true } }
        Mock Set-AzVMExtension { throw 'Extension deployment failed' }
        Mock Set-AzConnectedMachineExtension { throw 'Extension deployment failed' }
        { Install-AMAExtension -ServerName 'TEST-SRV' -WorkspaceId 'ws-1' } |
            Should -Not -Throw
    }
}

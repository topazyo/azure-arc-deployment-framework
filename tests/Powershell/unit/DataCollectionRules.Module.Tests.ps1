# Data collection rules (AR-49, AR-112, PR-48).
# Set-DataCollectionRules read .\Config\dcr-templates.json from the caller's working directory
# and looked for top-level 'security' and 'performance' keys. The file is in the module's config
# root and keeps each type under 'templates', and no template in it names a location or a
# resource group, so a Security or Performance rule now fails before any Azure call and says what
# the configuration lacks. Install-AMAExtension passed its rules as -Rules, a parameter
# Set-DataCollectionRules does not have; it now passes them as a Custom configuration and fails
# the installation when the rule configuration fails.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force
    $script:DcrId = '/subscriptions/sub-1/resourceGroups/rg-pr48/providers/Microsoft.Insights/dataCollectionRules/dcr-pr48'
    $script:WorkspaceId = 'ws-pr48'

    # None of these commands exists in the module: Az.Monitor is not a dependency, and
    # Test-DataCollectionRule and Test-AMAPrerequisites are defined nowhere. Mock needs a command
    # to replace, and Monitoring.Coverage.Tests.ps1 leaves global stubs of several of these names
    # with an empty param() behind, so define them unconditionally with the parameter names
    # Set-DataCollectionRules looks for (it picks DataFlow and DestinationLogAnalytic by name),
    # and put back whatever was there in AfterAll. [CmdletBinding()] makes an argument under any
    # other name fail to bind instead of landing unseen in $args.
    $script:SavedStubs = @{}
    foreach ($name in 'New-AzDataCollectionRule', 'New-AzDataCollectionRuleAssociation', 'Test-DataCollectionRule', 'Test-AMAPrerequisites', 'Set-AzVMExtension') {
        $existing = Get-Item -Path "Function:global:$name" -ErrorAction SilentlyContinue
        $script:SavedStubs[$name] = if ($existing) { $existing.ScriptBlock } else { $null }
    }
    Set-Item -Path Function:global:New-AzDataCollectionRule -Value {
        [CmdletBinding()]
        param($Name, $ResourceGroupName, $Location, $DataFlow, $DestinationLogAnalytic,
            $DataSourcePerformanceCounter, $DataSourceWindowsEventLog, $DataSourceSyslog)
        throw 'unmocked New-AzDataCollectionRule'
    }
    Set-Item -Path Function:global:New-AzDataCollectionRuleAssociation -Value {
        [CmdletBinding()]
        param($TargetResourceId, $AssociationName, $RuleId)
        throw 'unmocked New-AzDataCollectionRuleAssociation'
    }
    Set-Item -Path Function:global:Test-DataCollectionRule -Value {
        [CmdletBinding()]
        param($RuleId)
        throw 'unmocked Test-DataCollectionRule'
    }
    Set-Item -Path Function:global:Test-AMAPrerequisites -Value {
        [CmdletBinding()]
        param([string]$ServerName)
        throw 'unmocked Test-AMAPrerequisites'
    }
    Set-Item -Path Function:global:Set-AzVMExtension -Value {
        [CmdletBinding()]
        param($Name, $ServerName, $Publisher, $ExtensionType, $Settings, $ProtectedSettings)
        throw 'unmocked Set-AzVMExtension'
    }

    # A configuration that describes a rule: one stream, so one data flow.
    function script:New-FullRuleConfig {
        @{ location = 'eastus'; resourceGroup = 'rg-pr48'; dataSources = @{}; streams = @('Microsoft-Perf'); destinations = @{} }
    }

    # Points the module's config root at a directory for one call, and always puts it back:
    # a leaked config root would break every later file in the same run.
    function script:Invoke-WithConfigRoot {
        param([string]$Path, [scriptblock]$Call)
        $saved = InModuleScope $script:ModuleName { $script:ConfigPath }
        try {
            InModuleScope $script:ModuleName -Parameters @{ P = $Path } { param($P) $script:ConfigPath = $P }
            & $Call
        }
        finally {
            InModuleScope $script:ModuleName -Parameters @{ P = $saved } { param($P) $script:ConfigPath = $P }
        }
    }
}

AfterAll {
    foreach ($name in $script:SavedStubs.Keys) {
        if ($script:SavedStubs[$name]) {
            Set-Item -Path "Function:global:$name" -Value $script:SavedStubs[$name]
        }
        else {
            Remove-Item -Path "Function:global:$name" -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Set-DataCollectionRules reads the module templates and refuses an incomplete rule (AR-49)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock New-AzDataCollectionRule -ModuleName $m { [PSCustomObject]@{ Id = '/subscriptions/sub-1/resourceGroups/rg-pr48/providers/Microsoft.Insights/dataCollectionRules/dcr-pr48' } }
        Mock New-AzDataCollectionRuleAssociation -ModuleName $m { [PSCustomObject]@{ Id = '/assoc/pr48' } }
        Mock Test-DataCollectionRule -ModuleName $m { @{ Success = $true } }

        # The template path must not depend on the caller's working directory: run from a
        # directory that has no Config folder.
        $script:Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        Push-Location -Path $script:Work
    }

    AfterEach {
        Pop-Location
    }

    It 'refuses a <RuleType> rule under <Mode>: the shipped template names no location or resource group' -ForEach @(
        @{ RuleType = 'Security'; Mode = '-WhatIf' }
        @{ RuleType = 'Security'; Mode = '-Confirm:$false' }
        @{ RuleType = 'Performance'; Mode = '-WhatIf' }
        @{ RuleType = 'Performance'; Mode = '-Confirm:$false' }
    ) {
        $out = @(InModuleScope $script:ModuleName -Parameters @{ RuleType = $RuleType; WhatIf = ($Mode -eq '-WhatIf') } {
                param($RuleType, $WhatIf)
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType $RuleType -WhatIf:$WhatIf -Confirm:$false 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly "Data collection rule configuration for RuleType '$RuleType' is missing: location, resourceGroup, dataSources."
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    # Each type's template is complete and carries its own stream, so a rule built from the wrong
    # key (or from the other type) is refused or carries the other stream.
    It 'creates a <RuleType> rule from a template that names a location and a resource group' -ForEach @(
        @{ RuleType = 'Security'; Stream = 'Microsoft-SecurityEvent' }
        @{ RuleType = 'Performance'; Stream = 'Microsoft-Perf' }
    ) {
        $root = Join-Path $TestDrive 'config-full'
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        # 'dataSources' is an empty object: present, so the rule is not refused for it.
        Set-Content -Path (Join-Path $root 'dcr-templates.json') -Value '{"templates":{"security":{"location":"eastus","resourceGroup":"rg-pr48","dataSources":{},"streams":["Microsoft-SecurityEvent"],"destinations":{}},"performance":{"location":"eastus","resourceGroup":"rg-pr48","dataSources":{},"streams":["Microsoft-Perf"],"destinations":{}}}}'

        $out = @(Invoke-WithConfigRoot -Path $root -Call {
                InModuleScope $script:ModuleName -Parameters @{ RuleType = $RuleType } {
                    param($RuleType)
                    Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType $RuleType -Confirm:$false 3>$null
                }
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Location -eq 'eastus' -and $ResourceGroupName -eq 'rg-pr48' -and
            @($DataFlow).Count -eq 1 -and (@(@($DataFlow)[0].Streams) -join ',') -eq $Stream
        }
        Should -Invoke New-AzDataCollectionRuleAssociation -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'reports a template file it cannot read as a failure' {
        $root = Join-Path $TestDrive 'config-empty'
        New-Item -ItemType Directory -Path $root -Force | Out-Null

        $out = @(Invoke-WithConfigRoot -Path $root -Call {
                InModuleScope $script:ModuleName { Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Security -Confirm:$false 3>$null }
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -Match 'Cannot find path'
        $out[0].Error | Should -Match 'dcr-templates\.json'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'creates a Custom rule from a complete configuration' {
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = (New-FullRuleConfig) } {
                param($Cfg)
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Custom -CustomConfig $Cfg -Confirm:$false 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Location -eq 'eastus' -and $ResourceGroupName -eq 'rg-pr48' -and
            @($DestinationLogAnalytic)[0].WorkspaceResourceId -eq 'ws-pr48' -and
            @($DataFlow).Count -eq 1 -and @($DataFlow)[0].Streams -contains 'Microsoft-Perf' -and
            @($DataFlow)[0].Destinations -contains 'LA-Destination'
        }
        Should -Invoke New-AzDataCollectionRuleAssociation -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $RuleId -eq '/subscriptions/sub-1/resourceGroups/rg-pr48/providers/Microsoft.Insights/dataCollectionRules/dcr-pr48'
        }
        Should -Invoke Test-DataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $RuleId -eq '/subscriptions/sub-1/resourceGroups/rg-pr48/providers/Microsoft.Insights/dataCollectionRules/dcr-pr48'
        }
    }

    It 'creates a Custom rule with no data flow when the configuration has no streams' {
        $cfg = New-FullRuleConfig
        $cfg.streams = @()
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = $cfg } {
                param($Cfg)
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Custom -CustomConfig $Cfg -Confirm:$false 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $null -eq $DataFlow }
    }

    It 'refuses a Custom rule whose configuration lacks <Lacks>' -ForEach @(
        @{ Lacks = 'location'; Drop = 'location'; Set = $null; Missing = 'location' }
        @{ Lacks = 'resourceGroup'; Drop = 'resourceGroup'; Set = $null; Missing = 'resourceGroup' }
        @{ Lacks = 'dataSources'; Drop = 'dataSources'; Set = $null; Missing = 'dataSources' }
        @{ Lacks = 'a location (blank)'; Drop = $null; Set = @{ location = '   ' }; Missing = 'location' }
        @{ Lacks = 'a location (null)'; Drop = $null; Set = @{ location = $null }; Missing = 'location' }
    ) {
        $cfg = New-FullRuleConfig
        if ($Drop) { $cfg.Remove($Drop) }
        if ($Set) { foreach ($key in $Set.Keys) { $cfg[$key] = $Set[$key] } }

        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = $cfg } {
                param($Cfg)
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Custom -CustomConfig $Cfg -Confirm:$false 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly "Data collection rule configuration for RuleType 'Custom' is missing: $Missing."
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a Custom rule without a configuration' {
        $out = @(InModuleScope $script:ModuleName {
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Custom -Confirm:$false 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly "Data collection rule configuration for RuleType 'Custom' is missing: location, resourceGroup, dataSources."
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'creates nothing for a complete Custom rule under -WhatIf' {
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = (New-FullRuleConfig) } {
                param($Cfg)
                Set-DataCollectionRules -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -RuleType Custom -CustomConfig $Cfg -WhatIf 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Starting'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'Install-AMAExtension passes its rules as a Custom configuration (AR-112)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Test-AMAPrerequisites -ModuleName $m { @{ Success = $true } }
        Mock Set-AzVMExtension -ModuleName $m { [PSCustomObject]@{ StatusCode = 'OK' } }
        Mock New-AzDataCollectionRule -ModuleName $m { [PSCustomObject]@{ Id = '/subscriptions/sub-1/resourceGroups/rg-pr48/providers/Microsoft.Insights/dataCollectionRules/dcr-pr48' } }
        Mock New-AzDataCollectionRuleAssociation -ModuleName $m { [PSCustomObject]@{ Id = '/assoc/pr48' } }
        Mock Test-DataCollectionRule -ModuleName $m { @{ Success = $true } }
    }

    # The real Set-DataCollectionRules runs here; only the Azure cmdlets and the two helpers that
    # exist nowhere in the module are mocked.
    It 'configures the rules and records the step when the configuration is complete' {
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = (New-FullRuleConfig) } {
                param($Cfg)
                Install-AMAExtension -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -CollectionRules $Cfg 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        $dcrSteps = @($out[0].Steps | Where-Object { $_.Name -eq 'DCR Configuration' })
        $dcrSteps.Count | Should -Be 1
        $dcrSteps[0].Status | Should -BeExactly 'Success'
        $dcrSteps[0].ContainsKey('Error') | Should -BeFalse
        (@($dcrSteps[0].Details | ForEach-Object { $_.Action }) -join ',') | Should -BeExactly 'Create,Associate'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $Location -eq 'eastus' -and $ResourceGroupName -eq 'rg-pr48' -and @($DestinationLogAnalytic)[0].WorkspaceResourceId -eq 'ws-pr48'
        }
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Test-DataCollectionRule -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'fails the installation when the rules are <Shape>' -ForEach @(
        @{ Shape = 'an empty table'; Rules = @{} }
        @{ Shape = 'feature flags, not a rule configuration'; Rules = @{ SecurityEvents = $true; PerformanceCounters = $true } }
    ) {
        $message = "Data collection rule configuration for RuleType 'Custom' is missing: location, resourceGroup, dataSources."
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Rules = $Rules } {
                param($Rules)
                Install-AMAExtension -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -CollectionRules $Rules 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Failed'
        $out[0].Error | Should -BeExactly "Data collection rule configuration failed: $message"
        $dcrSteps = @($out[0].Steps | Where-Object { $_.Name -eq 'DCR Configuration' })
        $dcrSteps.Count | Should -Be 1
        $dcrSteps[0].Status | Should -BeExactly 'Failed'
        $dcrSteps[0].Error | Should -BeExactly $message
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'records the rule step as not run under -WhatIf, while the stubbed extension call is still made (Install-AMAExtension has no ShouldProcess, S8.2)' {
        # Install-AMAExtension has no -WhatIf of its own (S8.2, outside this card), so the
        # preference reaches Set-DataCollectionRules only through the caller's scope.
        $out = @(InModuleScope $script:ModuleName -Parameters @{ Cfg = (New-FullRuleConfig) } {
                param($Cfg)
                $WhatIfPreference = $true
                Install-AMAExtension -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' -CollectionRules $Cfg 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        $dcrSteps = @($out[0].Steps | Where-Object { $_.Name -eq 'DCR Configuration' })
        $dcrSteps.Count | Should -Be 1
        $dcrSteps[0].Status | Should -BeExactly 'Starting'
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 1 -Exactly
    }

    It 'configures no rules when none are given' {
        $out = @(InModuleScope $script:ModuleName {
                Install-AMAExtension -ServerName 'SRV-01.invalid' -WorkspaceId 'ws-pr48' 3>$null
            })
        $out.Count | Should -Be 1
        $out[0].Status | Should -BeExactly 'Success'
        @($out[0].Steps | Where-Object { $_.Name -eq 'DCR Configuration' }).Count | Should -Be 0
        Should -Invoke New-AzDataCollectionRule -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 1 -Exactly
    }
}

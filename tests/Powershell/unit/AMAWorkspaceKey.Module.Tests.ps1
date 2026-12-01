# Azure Monitor Agent takes no workspace key (AR-118, PR-74). Install-AMAExtension put
# -WorkspaceKey, a [string], into the extension's public Settings, and Deploy-ArcAgent
# accepted the key as a [string] (or from -ConfigurationParams) and forwarded it. AMA
# authenticates with the machine's managed identity, and its data collection rules name
# the destination, so both functions now refuse a key instead of carrying it.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force
    $script:Sentinel = 'PR74-SENTINEL-WSKEY-9c41'

    # Deploy-ArcAgent sets the framework log path to %TEMP% when it is unset; point it
    # into TestDrive for this file and restore the caller's value in AfterAll. Save the
    # VALUE: Get-Variable returns the live variable, which the next line would overwrite.
    $script:HadLogPath = [bool](Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue)
    $script:SavedLogPath = if ($script:HadLogPath) { $global:AzureArcFramework_LogPath } else { $null }
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'AMAWorkspaceKey.log'

    # Neither command exists in the module. Monitoring.Coverage.Tests.ps1 leaves global
    # stubs of both names with an empty param() behind, so define these unconditionally,
    # with the parameters the rows filter on, and put back whatever was there in AfterAll.
    # [CmdletBinding()] makes an argument under any other name fail to bind instead of
    # landing unseen in $args.
    $script:SavedStubs = @{}
    foreach ($name in 'Test-AMAPrerequisites', 'Set-AzVMExtension') {
        $existing = Get-Item -Path "Function:global:$name" -ErrorAction SilentlyContinue
        $script:SavedStubs[$name] = if ($existing) { $existing.ScriptBlock } else { $null }
    }
    Set-Item -Path Function:global:Test-AMAPrerequisites -Value {
        [CmdletBinding()]
        param([string]$ServerName)
        @{ Success = $true }
    }
    Set-Item -Path Function:global:Set-AzVMExtension -Value {
        [CmdletBinding()]
        param($Name, $ServerName, $Publisher, $ExtensionType, $Settings, $ProtectedSettings)
        [PSCustomObject]@{ StatusCode = 'OK' }
    }

    $script:InstallAma = InModuleScope $script:ModuleName { Get-Command -Name Install-AMAExtension -CommandType Function }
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

    if ($script:HadLogPath) {
        Set-Variable -Scope Global -Name AzureArcFramework_LogPath -Value $script:SavedLogPath
    }
    else {
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    }
}

Describe 'Install-AMAExtension takes no workspace key' {
    BeforeEach {
        Mock Test-AMAPrerequisites -ModuleName $script:ModuleName { @{ Success = $true } }
        Mock Set-AzVMExtension -ModuleName $script:ModuleName { [PSCustomObject]@{ StatusCode = 'OK' } }
    }

    It 'has no WorkspaceKey parameter' {
        $script:InstallAma.Parameters.Keys | Should -Not -Contain 'WorkspaceKey'
    }

    It 'refuses a -WorkspaceKey argument' {
        $err = {
            InModuleScope $script:ModuleName -Parameters @{ Key = $script:Sentinel } {
                param($Key)
                Install-AMAExtension -ServerName 'TEST-SRV.invalid' -WorkspaceId 'ws-1' -WorkspaceKey $Key
            }
        } | Should -Throw -PassThru
        # Called through InModuleScope, the error ID ends in ',InModuleScope': compare the prefix.
        $err.FullyQualifiedErrorId | Should -BeLike 'NamedParameterNotFound,*'
        $err.Exception.Message | Should -BeLike "*parameter name 'WorkspaceKey'*"
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a key passed as the third positional argument' {
        $err = {
            InModuleScope $script:ModuleName -Parameters @{ Key = $script:Sentinel } {
                param($Key)
                Install-AMAExtension 'TEST-SRV.invalid' 'ws-1' $Key
            }
        } | Should -Throw -PassThru
        # The third position now belongs to -CollectionRules, a [hashtable].
        $err.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentTransformationError,*'
        $err.Exception.Message | Should -BeLike "*parameter 'CollectionRules'*"
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'sends only the workspace ID in public Settings and no ProtectedSettings' {
        # Premise first: at base the key is Mandatory, and calling without it would prompt.
        $script:InstallAma.Parameters.Keys | Should -Not -Contain 'WorkspaceKey'

        # A key the README tells operators to keep in ARC_WORKSPACE_KEY must not be picked
        # up from the environment either.
        $savedKey = $env:ARC_WORKSPACE_KEY
        $env:ARC_WORKSPACE_KEY = $script:Sentinel
        try {
            $result = InModuleScope $script:ModuleName { Install-AMAExtension -ServerName 'TEST-SRV.invalid' -WorkspaceId 'ws-1' }
        }
        finally {
            $env:ARC_WORKSPACE_KEY = $savedKey
        }

        $result.Status | Should -Be 'Success'
        Should -Invoke Set-AzVMExtension -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            ((@($PesterBoundParameters.Keys) | Sort-Object) -join ',') -ceq 'ExtensionType,Name,Publisher,ServerName,Settings' -and
            ((@($Settings.Keys) | Sort-Object) -join ',') -ceq 'workspaceId' -and
            $Settings['workspaceId'] -ceq 'ws-1' -and
            -not ((ConvertTo-Json -InputObject $PesterBoundParameters -Depth 6) -like "*$($script:Sentinel)*")
        }
    }
}

Describe 'Deploy-ArcAgent takes no workspace key' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Test-ArcPrerequisites -ModuleName $script:ModuleName { @{ Success = $true; Checks = @() } }
        Mock Backup-ArcConfiguration -ModuleName $script:ModuleName { @{ Path = 'backup-path' } }
        Mock Restore-ArcConfiguration -ModuleName $script:ModuleName { $true }
        Mock Install-ArcAgentInternal -ModuleName $script:ModuleName { @{ Success = $true } }
        Mock Install-AMAExtension -ModuleName $script:ModuleName { @{ Success = $true } }
        Mock Set-DataCollectionRules -ModuleName $script:ModuleName { @{ Status = 'Success'; Changes = @() } }
        Mock Test-DeploymentHealth -ModuleName $script:ModuleName { @{ Success = $true } }
    }

    It 'has no WorkspaceKey parameter' {
        (Get-Module -Name $script:ModuleName).ExportedCommands['Deploy-ArcAgent'].Parameters.Keys |
            Should -Not -Contain 'WorkspaceKey'
    }

    It 'refuses a -WorkspaceKey argument' {
        $err = { Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -WorkspaceKey $script:Sentinel } | Should -Throw -PassThru
        $err.FullyQualifiedErrorId | Should -BeLike 'NamedParameterNotFound,Deploy-ArcAgent*'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'refuses a key passed as the fourth positional argument' {
        $err = { Deploy-ArcAgent 'TEST-SRV.invalid' @{} 'ws-1' $script:Sentinel } | Should -Throw -PassThru
        $err.FullyQualifiedErrorId | Should -BeLike 'PositionalParameterNotFound,Deploy-ArcAgent*'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'deploys AMA with a workspace ID and no key' {
        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -WorkspaceId 'ws-1'

        $result.Status | Should -Be 'Success'
        $result.AMADeployed | Should -BeTrue
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            ((@($PesterBoundParameters.Keys) | Sort-Object) -join ',') -ceq 'ServerName,WorkspaceId' -and
            $WorkspaceId -ceq 'ws-1'
        }
    }

    It 'deploys AMA with a workspace ID that comes only from -ConfigurationParams' {
        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams @{ WorkspaceId = 'ws-from-config' }

        $result.Status | Should -Be 'Success'
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            ((@($PesterBoundParameters.Keys) | Sort-Object) -join ',') -ceq 'ServerName,WorkspaceId' -and
            $WorkspaceId -ceq 'ws-from-config'
        }
    }

    It 'does not forward or log a WorkspaceKey found in -ConfigurationParams' {
        $config = @{ WorkspaceId = 'ws-from-config'; WorkspaceKey = $script:Sentinel }

        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams $config

        $result.Status | Should -Be 'Success'
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            ((@($PesterBoundParameters.Keys) | Sort-Object) -join ',') -ceq 'ServerName,WorkspaceId' -and
            $WorkspaceId -ceq 'ws-from-config'
        }
        # Positive control: the Write-Log mock does see this function's messages.
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            "$Message" -like '*Starting deployment*'
        }
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter {
            "$Message" -like "*$($script:Sentinel)*"
        }
        ($result | ConvertTo-Json -Depth 6) | Should -Not -BeLike "*$($script:Sentinel)*"
    }

    It 'refuses -DeployAMA without a workspace ID even when a key is configured' {
        $config = @{ WorkspaceKey = $script:Sentinel }

        $err = { Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams $config } | Should -Throw -PassThru
        $err.Exception.Message | Should -BeExactly 'WorkspaceId is required for AMA deployment'
        Should -Invoke Test-ArcPrerequisites -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'returns the same refusal as a Failed result under -ErrorAction SilentlyContinue' {
        $config = @{ WorkspaceKey = $script:Sentinel }

        $result = Deploy-ArcAgent -ServerName 'TEST-SRV.invalid' -DeployAMA -ConfigurationParams $config -ErrorAction SilentlyContinue

        # This early return is emitted again by end{} (pipeline pollution, PR-43), so check
        # every emitted object rather than their count.
        @($result).Count | Should -BeGreaterThan 0
        foreach ($emitted in @($result)) {
            $emitted.Status | Should -Be 'Failed'
            $emitted.Error | Should -BeExactly 'WorkspaceId is required for AMA deployment'
        }
        Should -Invoke Install-AMAExtension -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

Describe 'No workspace key parameter or setting in the AMA deployment sources' {
    It 'declares no WorkspaceKey parameter and no workspaceKey setting in <File>' -ForEach @(
        @{ File = 'monitoring\Install-AMAExtension.ps1' }
        @{ File = 'core\Deploy-ArcAgent.ps1' }
    ) {
        $path = Join-Path $script:SrcRoot $File
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty

        # Every function in the file, including Deploy-ArcAgent.ps1's script-mode fallback stub.
        $keyParameters = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.ParameterAst] -and
                $node.Name.VariablePath.UserPath -eq 'WorkspaceKey'
            }, $true)
        @($keyParameters).Count | Should -Be 0

        $keySettings = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.HashtableAst] -and
                @($node.KeyValuePairs | Where-Object { "$($_.Item1.Extent.Text)".Trim('''"') -eq 'workspaceKey' }).Count -gt 0
            }, $true)
        @($keySettings).Count | Should -Be 0

        # Help text, examples, messages and the fallback stub included: the name is gone.
        Get-Content -LiteralPath $path -Raw | Should -Not -Match 'WorkspaceKey'
    }
}

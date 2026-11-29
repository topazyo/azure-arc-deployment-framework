# Start-ArcDiagnostics -> Get-DataCollectionStatus builds a Log Analytics (KQL) query from
# -ServerName (N-4, PR-37). A name that is not a plain host name must be rejected, with the
# data-collection section reporting Status 'Error', before any query is built: crafted text
# such as "' | where 1==1 //" must never reach Invoke-AzOperationalInsightsQuery.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force

    # Az.OperationalInsights need not be installed. Give the module its own stub with the
    # real parameter names: a module-scope function shadows any global or Az definition, and
    # Mock -ModuleName replaces it. It is removed in AfterAll (and dies with the module).
    InModuleScope $script:ModuleName {
        function script:Invoke-AzOperationalInsightsQuery {
            param([string]$WorkspaceId, [string]$Query)
            throw 'Invoke-AzOperationalInsightsQuery test stub: mock it.'
        }
    }

    # Start-ArcDiagnostics keeps a preset framework log path; point it into TestDrive.
    $script:SavedLogPath = Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    $global:AzureArcFramework_LogPath = Join-Path $TestDrive 'ArcDiagnostics.Kql.log'
}

AfterAll {
    InModuleScope $script:ModuleName {
        Remove-Item -Path Function:\Invoke-AzOperationalInsightsQuery -ErrorAction SilentlyContinue
    }
    if ($script:SavedLogPath) {
        Set-Variable -Scope Global -Name AzureArcFramework_LogPath -Value $script:SavedLogPath.Value
    }
    else {
        Remove-Variable -Scope Global -Name AzureArcFramework_LogPath -ErrorAction SilentlyContinue
    }
}

Describe 'Get-DataCollectionStatus query input (N-4)' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Invoke-AzOperationalInsightsQuery -ModuleName $script:ModuleName {
            [PSCustomObject]@{ Results = [PSCustomObject]@{ LastHeartbeat = Get-Date } }
        }
    }

    It 'rejects <Case> before building the query' -ForEach @(
        @{ Case = 'a quote that closes the KQL string literal'; Name = "SRV01' | where 1==1 //" }
        @{ Case = 'a trailing newline'; Name = "SRV01`n" }
        @{ Case = 'a backslash'; Name = 'SRV01\x' }
        @{ Case = 'an empty name'; Name = '' }
        @{ Case = 'a leading hyphen'; Name = '-SRV01' }
        @{ Case = 'a name longer than 253 characters'; Name = 'a' * 254 }
    ) {
        $result = InModuleScope $script:ModuleName -Parameters @{ Name = $Name } {
            param($Name)
            Get-DataCollectionStatus -ServerName $Name -WorkspaceId 'ws-test'
        } 3>$null

        $result.Status | Should -Be 'Error'
        $result.Message | Should -Match 'not a valid host name'
        Should -Invoke Invoke-AzOperationalInsightsQuery -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'queries a valid host name as an exact string literal' {
        $result = InModuleScope $script:ModuleName {
            Get-DataCollectionStatus -ServerName 'SRV-01.contoso.com' -WorkspaceId 'ws-test'
        }

        $result.Status | Should -Be 'Active'
        Should -Invoke Invoke-AzOperationalInsightsQuery -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $WorkspaceId -eq 'ws-test' -and $Query -match "\| where Computer == 'SRV-01\.contoso\.com'\r?\n"
        }
    }
}

Describe 'Start-ArcDiagnostics with a crafted server name (N-4)' {
    BeforeEach {
        $m = $script:ModuleName
        Mock Write-Log -ModuleName $m { }
        Mock Write-Progress -ModuleName $m { }
        Mock Get-SystemState -ModuleName $m { @{} }
        Mock Get-Service -ModuleName $m {
            [PSCustomObject]@{ Status = 'Running'; StartType = 'Automatic'; DependentServices = @() }
        }
        Mock Get-ArcAgentConfig -ModuleName $m { @{} }
        Mock Get-LastHeartbeat -ModuleName $m { $null }
        Mock Get-AMAConfig -ModuleName $m { @{} }
        Mock Get-DCRAssociationStatus -ModuleName $m { @{} }
        Mock Test-ArcConnectivity -ModuleName $m { @{ Success = $true } }
        Mock Test-AMAConnectivity -ModuleName $m { @{ Success = $true } }
        Mock Get-ProxyConfiguration -ModuleName $m { @{} }
        Mock Test-NetworkPaths -ModuleName $m { @() }
        Mock Get-ArcAgentLogs -ModuleName $m { @() }
        Mock Get-AMALogs -ModuleName $m { @() }
        Mock Get-SystemLogs -ModuleName $m { @() }
        Mock Get-SecurityLogs -ModuleName $m { @() }
        Mock Invoke-AzOperationalInsightsQuery -ModuleName $m {
            [PSCustomObject]@{ Results = [PSCustomObject]@{ LastHeartbeat = Get-Date } }
        }
    }

    It 'reports the data-collection section as an error and never runs the query' {
        # The export file name is also built from -ServerName, so this name makes the export
        # fail (a separate finding for PR-38); only the query section is asserted here.
        $result = Start-ArcDiagnostics -ServerName "SRV01' | where 1==1 //" -WorkspaceId 'ws-test' -OutputPath $TestDrive 3>$null

        $result.AMAStatus.DataCollection.Status | Should -Be 'Error'
        $result.AMAStatus.DataCollection.Message | Should -Not -Match 'where 1==1'
        Should -Invoke Invoke-AzOperationalInsightsQuery -ModuleName $script:ModuleName -Times 0 -Exactly
    }
}

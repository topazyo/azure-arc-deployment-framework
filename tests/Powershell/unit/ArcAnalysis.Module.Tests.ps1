# Invoke-ArcAnalysis in module mode, where Set-StrictMode -Version Latest applies (AR-13,
# PR-40). Start-ArcDiagnostics returns a PSCustomObject whose ArcStatus is a hashtable, and
# the troubleshooter fallback passes an ordered dictionary, so every read must work on a
# dictionary and on an object, and a missing name must read as $null instead of throwing.
# The Arc service state fails closed: an absent himds service (ServiceStatus present but
# $null) and a failed service query (ArcStatus carries the collector's Status) are findings,
# never 'No immediate remediation required'.
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    Import-Module (Join-Path $PSScriptRoot '..\..\..\src\Powershell\AzureArcFramework.psd1') -Force
    $script:NoAction = 'No immediate remediation required; continue monitoring.'

    # The shape Start-ArcDiagnostics returns (core/Start-ArcDiagnostics.ps1: a hashtable
    # cast to PSCustomObject, with ArcStatus built by Invoke-DiagnosticCollector).
    function script:New-DiagnosticsResult {
        param([hashtable]$ArcStatus, [hashtable]$AMAStatus = @{}, [string]$ServerName = 'ARC-SRV.invalid')
        [PSCustomObject]@{
            Timestamp        = Get-Date
            ServerName       = $ServerName
            SystemState      = @{}
            ArcStatus        = $ArcStatus
            AMAStatus        = $AMAStatus
            Connectivity     = @{}
            Logs             = @{}
            DetailedAnalysis = @{}
        }
    }
}

Describe 'Invoke-ArcAnalysis in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
    }

    Context 'input shapes' {
        It 'scores a stopped service in a hashtable ArcStatus at 0.9' {
            $result = Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'ARC-SRV.invalid'; ArcStatus = @{ ServiceStatus = 'Stopped' } }
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Contain 'Arc:ServiceNotRunning'
            $result.RiskScore | Should -Be 0.9
            $result.Recommendations | Should -Contain 'Restart the Azure Arc agent service (himds).'
        }

        It 'accepts the Start-ArcDiagnostics result and scores its stopped service' {
            $data = New-DiagnosticsResult -ArcStatus @{
                ServiceStatus = 'Stopped'; StartType = 'Automatic'
                Configuration = @{ Status = 'NotImplemented'; Message = 'x is not implemented.' }
                LastHeartbeat = $null
            }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ServerName | Should -BeExactly 'ARC-SRV.invalid'
            $result.Findings | Should -Contain 'Arc:ServiceNotRunning'
            $result.RiskScore | Should -Be 0.9
        }

        It 'accepts the Start-ArcDiagnostics result and scores its running service' {
            $result = Invoke-ArcAnalysis -DiagnosticData (New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Running'; StartType = 'Automatic' })
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Be @('ArcAnalysis:Completed', 'Arc:ServiceRunning')
            $result.RiskScore | Should -Be 0.1
            $result.Recommendations | Should -Be @($script:NoAction)
        }

        It 'reads a PSCustomObject ArcStatus inside a PSCustomObject' {
            $data = [PSCustomObject]@{ ServerName = 'ARC-SRV.invalid'; ArcStatus = [PSCustomObject]@{ ServiceStatus = 'Stopped' } }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Contain 'Arc:ServiceNotRunning'
        }

        It 'accepts an ordered dictionary, as the troubleshooter fallback passes' {
            $data = [ordered]@{ ServerName = 'ARC-SRV.invalid'; ArcStatus = [ordered]@{ ServiceStatus = 'Stopped' } }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ServerName | Should -BeExactly 'ARC-SRV.invalid'
            $result.Findings | Should -Contain 'Arc:ServiceNotRunning'
            $result.RiskScore | Should -Be 0.9
        }

        It 'reads the legacy Service field from a hashtable ArcStatus' {
            $result = Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'ARC-SRV.invalid'; ArcStatus = @{ Service = 'Stopped' } }
            $result.Findings | Should -Contain 'Arc:ServiceNotRunning'
            $result.RiskScore | Should -Be 0.9
        }

        It 'does not throw when a hashtable has no ServerName' {
            $result = Invoke-ArcAnalysis -DiagnosticData @{ ArcStatus = @{ ServiceStatus = 'Running' } }
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ServerName | Should -BeNullOrEmpty
            $result.Findings | Should -Contain 'Arc:ServiceRunning'
        }

        It 'does not throw when an object has no ServerName' {
            $result = Invoke-ArcAnalysis -DiagnosticData ([PSCustomObject]@{ ArcStatus = @{ ServiceStatus = 'Running' } })
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.ServerName | Should -BeNullOrEmpty
            $result.Findings | Should -Contain 'Arc:ServiceRunning'
        }

        It 'reads AMAStatus from the Start-ArcDiagnostics result only with -IncludeAMA' {
            $data = New-DiagnosticsResult -ArcStatus @{ ServiceStatus = 'Running' } -AMAStatus @{ ServiceStatus = 'Running' }
            (Invoke-ArcAnalysis -DiagnosticData $data -IncludeAMA).Findings | Should -Contain 'AMA'
            (Invoke-ArcAnalysis -DiagnosticData $data).Findings | Should -Not -Contain 'AMA'
        }
    }

    Context 'Arc service state that could not be read' {
        It 'reports an absent himds service as not found at 0.9' {
            $result = Invoke-ArcAnalysis -DiagnosticData (New-DiagnosticsResult -ArcStatus @{ ServiceStatus = $null; StartType = $null })
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Contain 'Arc:ServiceNotFound'
            $result.Findings | Should -Not -Contain 'Arc:ServiceRunning'
            $result.RiskScore | Should -Be 0.9
            $result.Recommendations | Should -Be @('Install or reconnect the Azure Arc agent: the himds service was not found.')
        }

        It 'reports a failed service query as unknown at 0.5' {
            $data = New-DiagnosticsResult -ArcStatus @{
                Status = 'Error'; Message = 'Access is denied.'
                Configuration = @{}; LastHeartbeat = $null
            }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Contain 'Arc:ServiceStatusUnknown'
            $result.RiskScore | Should -Be 0.5
            $result.Recommendations | Should -Be @('Re-run diagnostics: the Azure Arc agent service state could not be read (Error).')
        }

        It 'reports a NotImplemented service query as unknown at 0.5' {
            $result = Invoke-ArcAnalysis -DiagnosticData (New-DiagnosticsResult -ArcStatus @{ Status = 'NotImplemented'; Message = 'x is not implemented.' })
            $result.Findings | Should -Contain 'Arc:ServiceStatusUnknown'
            $result.RiskScore | Should -Be 0.5
            $result.Recommendations | Should -Not -Contain $script:NoAction
        }

        It 'reads an absent service from a PSCustomObject ArcStatus as not found' {
            $data = [PSCustomObject]@{ ServerName = 'ARC-SRV.invalid'; ArcStatus = [PSCustomObject]@{ ServiceStatus = $null } }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.Findings | Should -Contain 'Arc:ServiceNotFound'
            $result.RiskScore | Should -Be 0.9
        }

        It 'reads a failed query from a PSCustomObject ArcStatus as unknown' {
            $data = [PSCustomObject]@{ ServerName = 'ARC-SRV.invalid'; ArcStatus = [PSCustomObject]@{ Status = 'Error'; Message = 'Access is denied.' } }
            $result = Invoke-ArcAnalysis -DiagnosticData $data
            $result.Findings | Should -Contain 'Arc:ServiceStatusUnknown'
            $result.Findings | Should -Not -Contain 'Arc:ServiceNotFound'
            $result.RiskScore | Should -Be 0.5
        }

        It 'does not put the collector message into the recommendation' {
            $result = Invoke-ArcAnalysis -DiagnosticData (New-DiagnosticsResult -ArcStatus @{ Status = 'Error'; Message = 'secret-ish detail' })
            ($result.Recommendations -join ' ') | Should -Not -Match 'secret-ish'
        }

        It 'adds no Arc finding when ArcStatus is empty' {
            $result = Invoke-ArcAnalysis -DiagnosticData (New-DiagnosticsResult -ArcStatus @{})
            $result.Findings | Should -Be @('ArcAnalysis:Completed')
            $result.RiskScore | Should -Be 0.1
            $result.Recommendations | Should -Be @($script:NoAction)
        }

        It 'adds no Arc finding when there is no ArcStatus' {
            $result = Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'ARC-SRV.invalid' }
            $result.PSObject.Properties.Name | Should -Not -Contain 'Error'
            $result.Findings | Should -Be @('ArcAnalysis:Completed')
            $result.RiskScore | Should -Be 0.1
        }
    }

    Context '-ConfigPath' {
        It 'does not read the -ConfigPath file' {
            $path = Join-Path $TestDrive 'patterns.json'
            Set-Content -LiteralPath $path -Value '{ not json'
            $result = Invoke-ArcAnalysis -DiagnosticData @{ ServerName = 'ARC-SRV.invalid' } -ConfigPath $path -WarningVariable warnings -WarningAction SilentlyContinue
            @($warnings).Count | Should -Be 0
            $result.Findings | Should -Be @('ArcAnalysis:Completed')
        }
    }
}

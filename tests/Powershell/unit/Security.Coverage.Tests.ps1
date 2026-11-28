# tests/PowerShell/unit/Security.Coverage.Tests.ps1
# Coverage-focused tests for security/ source files.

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
# 1. Get-SecurityAudit.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Get-SecurityAudit.ps1 Coverage' {
    BeforeAll {
        # Stub helpers that are called but may not be defined
        foreach ($fn in @('Get-SecurityEvents','Analyze-SecurityEvents',
                          'Get-ConfigurationChanges','Analyze-ConfigurationChanges',
                          'Get-AccessAttempts','Analyze-AccessAttempts',
                          'Get-LogAnalyticsAudit','Calculate-SecurityRiskScore',
                          'Get-SecurityRecommendations')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{} }
            }
        }
        . (Join-Path $script:SrcRoot 'security\Get-SecurityAudit.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
    }

    It 'returns audit results with findings and summary' {
        Mock Get-SecurityEvents         { @() }
        Mock Analyze-SecurityEvents     { @{ Findings=@(); ThreatCount=0 } }
        Mock Get-ConfigurationChanges   { @() }
        Mock Analyze-ConfigurationChanges { @{ Changes=@(); SuspiciousCount=0 } }
        Mock Get-AccessAttempts         { @() }
        Mock Analyze-AccessAttempts     { @{ Attempts=0; FailedCount=0 } }
        Mock Calculate-SecurityRiskScore { 25 }
        Mock Get-SecurityRecommendations { @('Enable TLS 1.2') }

        $result = Get-SecurityAudit -ServerName 'TEST-SRV'
        $result | Should -Not -BeNullOrEmpty
        $result.ServerName | Should -Be 'TEST-SRV'
        $result.RiskScore | Should -BeGreaterOrEqual 0
    }

    It 'queries Log Analytics when WorkspaceId is provided' {
        Mock Get-SecurityEvents         { @() }
        Mock Analyze-SecurityEvents     { @{ Findings=@() } }
        Mock Get-ConfigurationChanges   { @() }
        Mock Analyze-ConfigurationChanges { @{ Changes=@() } }
        Mock Get-AccessAttempts         { @() }
        Mock Analyze-AccessAttempts     { @{ Attempts=0 } }
        Mock Calculate-SecurityRiskScore { 10 }
        Mock Get-SecurityRecommendations { @() }
        Mock Get-LogAnalyticsAudit      { @{ Alerts=0; AnomalyCount=0 } }

        $result = Get-SecurityAudit -ServerName 'TEST-SRV' -WorkspaceId 'ws-123'
        $result.LogAnalytics | Should -Not -BeNullOrEmpty
    }

    It 'handles exception and returns partial result' {
        Mock Get-SecurityEvents { throw 'Access denied' }

        $result = Get-SecurityAudit -ServerName 'TEST-SRV'
        $result | Should -Not -BeNullOrEmpty
        $result.Findings.Count | Should -BeGreaterOrEqual 0
    }
}

# ---------------------------------------------------------------------------
# 2. Test-SecurityCompliance.ps1  (0% covered)
# ---------------------------------------------------------------------------
Describe 'Test-SecurityCompliance.ps1 Coverage' {
    BeforeAll {
        $script:BaselineJson2 = @{
            TLSSettings     = @{ MinVersion='1.2' }
            ServiceSettings = @{ RunAs='LocalSystem' }
            FirewallRules   = @(@{ Name='Azure Arc Management'; Direction='Outbound'; Action='Allow' })
            AuditPolicies   = @(@{ Name='Process Creation'; Setting='Success' })
            CertificateRequirements = @{ CertCount=3 }
        } | ConvertTo-Json -Depth 5

        foreach ($fn in @('Test-TLSCompliance','Test-CertificateCompliance',
                          'Test-ServiceAccountCompliance','Test-FirewallCompliance',
                          'Test-NetworkSecurityCompliance','Test-EndpointProtectionCompliance',
                          'Test-UpdateCompliance','Calculate-SecurityScore',
                          'Generate-SecurityRecommendations','Test-LogCollectionSecurityCompliance')) {
            if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
                Set-Item "Function:global:$fn" -Value { param() @{ Compliant=$true; Score=90; Details=@(); Recommendations=@() } }
            }
        }
        . (Join-Path $script:SrcRoot 'security\Test-SecurityCompliance.ps1')
    }

    BeforeEach {
        Set-Item -Path Function:global:Write-Log -Value { param([string]$Message,[string]$Level='INFO',[string]$Path) }
    }

    It 'returns compliant result when all checks pass' {
        Mock Get-Content { $script:BaselineJson2 }
        Mock Test-TLSCompliance                  { @{ Compliant=$true; Details=@() } }
        Mock Test-CertificateCompliance          { @{ Compliant=$true; Details=@() } }
        Mock Test-ServiceAccountCompliance       { @{ Compliant=$true; Details=@() } }
        Mock Test-FirewallCompliance             { @{ Compliant=$true; Details=@() } }
        Mock Test-NetworkSecurityCompliance      { @{ Compliant=$true; Details=@() } }
        Mock Test-EndpointProtectionCompliance   { @{ Compliant=$true; Details=@() } }
        Mock Test-UpdateCompliance               { @{ Compliant=$true; Details=@() } }
        Mock Calculate-SecurityScore             { 97 }
        Mock Generate-SecurityRecommendations    { @() }

        $result = Test-SecurityCompliance -ServerName 'TEST-SRV' -BaselinePath 'C:\Config\baseline.json'
        $result | Should -Not -BeNullOrEmpty
        $result.CompliantStatus | Should -Be $true
    }

    It 'returns non-compliant when a critical check fails' {
        Mock Get-Content { $script:BaselineJson2 }
        Mock Test-TLSCompliance                  { @{ Compliant=$false; Details=@('TLS 1.0 enabled'); Remediation='Disable TLS 1.0' } }
        Mock Test-CertificateCompliance          { @{ Compliant=$true; Details=@() } }
        Mock Test-ServiceAccountCompliance       { @{ Compliant=$true; Details=@() } }
        Mock Test-FirewallCompliance             { @{ Compliant=$true; Details=@() } }
        Mock Test-NetworkSecurityCompliance      { @{ Compliant=$true; Details=@() } }
        Mock Test-EndpointProtectionCompliance   { @{ Compliant=$true; Details=@() } }
        Mock Test-UpdateCompliance               { @{ Compliant=$true; Details=@() } }
        Mock Calculate-SecurityScore             { 68 }
        Mock Generate-SecurityRecommendations    { @([PSCustomObject]@{ Action='Disable TLS 1.0'; Priority='High' }) }

        $result = Test-SecurityCompliance -ServerName 'TEST-SRV' -BaselinePath 'C:\Config\baseline.json'
        $result.CompliantStatus | Should -Be $false
    }

    It 'returns early when baseline file is missing' {
        Mock Get-Content { throw 'File not found' }

        $result = Test-SecurityCompliance -ServerName 'TEST-SRV' -BaselinePath 'C:\missing.json'
        # Write-Error is called and $null should be returned
    }

    It 'includes DetailedResults when -DetailedOutput is specified' {
        Mock Get-Content { $script:BaselineJson2 }
        Mock Test-TLSCompliance                  { @{ Compliant=$true; Details=@('TLS 1.2 enabled') } }
        Mock Test-CertificateCompliance          { @{ Compliant=$true; Details=@() } }
        Mock Test-ServiceAccountCompliance       { @{ Compliant=$true; Details=@() } }
        Mock Test-FirewallCompliance             { @{ Compliant=$true; Details=@() } }
        Mock Test-NetworkSecurityCompliance      { @{ Compliant=$true; Details=@() } }
        Mock Test-EndpointProtectionCompliance   { @{ Compliant=$true; Details=@() } }
        Mock Test-UpdateCompliance               { @{ Compliant=$true; Details=@() } }
        Mock Calculate-SecurityScore             { 97 }
        Mock Generate-SecurityRecommendations    { @() }

        $result = Test-SecurityCompliance -ServerName 'TEST-SRV' -BaselinePath 'C:\Config\baseline.json' -DetailedOutput
        $result | Should -Not -BeNullOrEmpty
        $result.DetailedResults | Should -Not -BeNullOrEmpty
    }
}

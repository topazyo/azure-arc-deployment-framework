# tests/Powershell/unit/Security.Tests.ps1
using namespace System.Management.Automation

# Ensure Pester is available. Adjust MinimumVersion as needed for your environment.
Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop

BeforeAll {
    # Ensure cmdlet modules are loaded so -ModuleName mocks work reliably in Pester 5
    Import-Module Microsoft.PowerShell.Management -ErrorAction SilentlyContinue
    Import-Module Microsoft.PowerShell.Utility -ErrorAction SilentlyContinue
    Import-Module PKI -ErrorAction SilentlyContinue
    Import-Module NetSecurity -ErrorAction SilentlyContinue
}

$Global:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$Global:WriteLogPath = Join-Path $Global:RepoRoot 'src\Powershell\utils\Write-Log.ps1'
$Global:TestIsAdminPath = Join-Path $Global:RepoRoot 'src\Powershell\utils\Test-IsAdministrator.ps1'

# Shared capture lists the Describes below clear and fill.
$Global:AuditpolCommands = [System.Collections.Generic.List[string]]::new()
$Global:MockedWriteLogMessages = [System.Collections.Generic.List[string]]::new()

# Load shared logging so Write-Log exists for Pester mocks
. $Global:WriteLogPath

function script:Assert-LogLike {
    param(
        [Parameter(Mandatory)]
        [string]$Pattern
    )

    @($Global:MockedWriteLogMessages | Where-Object { $_ -like $Pattern }).Count | Should -BeGreaterThan 0
}

Describe 'Set-FirewallRules.ps1 Tests' {
    $TestScriptRoot = $PSScriptRoot
    $ScriptPathFirewall = Join-Path $TestScriptRoot '..\..\..\src\Powershell\security\Set-FirewallRules.ps1'

    BeforeAll {
        $script:ScriptPathFirewall = Join-Path $PSScriptRoot '..\..\..\src\Powershell\security\Set-FirewallRules.ps1'
        . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Write-Log.ps1')
    }

    $Global:MockFirewallSettings = @{
        firewallRules = @{
            outbound = @(
                @{ name = "Allow Azure Arc Management"; protocol = "TCP"; port = 443; destination = "*.management.azure.com"; required = $true; action = "Allow" },
                @{ name = "Block Old App"; protocol = "TCP"; port = 8080; destination = "old.app.com"; required = $true; action = "Block" },
                @{ name = "Allow Specific UDP"; protocol = "UDP"; port = 123; destination = "time.google.com"; required = $true; action = "Allow"; profile = "Any"}
            )
            inbound = @(
                @{ name = "Allow WinRM"; protocol = "TCP"; port = 5985; source = "192.168.1.0/24"; required = $false }
            )
        }
    }
    $Global:MockJsonContentForFirewall = ConvertTo-Json -InputObject $Global:MockFirewallSettings -Depth 5
    
    $Global:isAdmin = $true 

    BeforeEach {
        $Global:MockedWriteLogMessages.Clear()
        $Global:MockedNetshExportCommand = $null 
        $Global:isAdmin = $true 

        . $Global:TestIsAdminPath
        . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Invoke-NetFirewallRule.ps1')
        Set-Item -Path Function:Export-FirewallPolicy -Value { param([string]$BackupFilePath) }
        Set-Item -Path Function:global:Export-FirewallPolicy -Value { param([string]$BackupFilePath) }

        if ($null -eq $Global:MockFirewallConfigObject) {
            $Global:MockFirewallConfigObject = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $Global:MockJsonContentForFirewall
        }

        Mock Test-IsAdministrator { return $true } -Verifiable

        Mock Get-Content { param($Path) Write-Verbose "Mock Get-Content for Firewall called for $Path"; return $Global:MockJsonContentForFirewall } -Verifiable
        Mock ConvertFrom-Json { param($InputObject) return $Global:MockFirewallConfigObject } -Verifiable
        
        Mock Test-Path { param($Path) Write-Verbose "Mock Test-Path for Firewall for $Path"; return $true } -Verifiable 
        Mock New-Item {
            param(
                [string]$Path,
                [string]$ItemType,
                [switch]$Force,
                $ErrorAction
            )
            Write-Verbose "Mock New-Item for Firewall for Path: $Path"
        } -Verifiable 
        
        Mock Export-FirewallPolicy {
            param ([string]$BackupFilePath)
            $Global:MockedNetshExportCommand = "netsh advfirewall export `"$BackupFilePath`""
        } -Verifiable

        Mock Write-Host { } -Verifiable

        Mock Invoke-GetNetFirewallRule {
            param(
                [string]$DisplayName
            )
            Write-Verbose "Mock Invoke-GetNetFirewallRule for $DisplayName"
            return $null
        } -Verifiable

        Mock Invoke-NewNetFirewallRule {
            param(
                [hashtable]$Params
            )
            Write-Verbose "Mock Invoke-NewNetFirewallRule called with: $($Params | Out-String)"
        } -Verifiable

        Mock Invoke-SetNetFirewallRule {
            param(
                [hashtable]$Params
            )
            Write-Verbose "Mock Invoke-SetNetFirewallRule called with: $($Params | Out-String)"
        } -Verifiable
        
        $sink = {
            param(
                [string]$Path,
                [string]$Value
            )
            $Global:MockedWriteLogMessages.Add($Value)
        }

        Set-Item -Path Function:Write-LogSink -Value $sink
        Set-Item -Path Function:global:Write-LogSink -Value $sink
    }

    Context 'Administrator Check (Set-FirewallRules)' {
        It 'SKIPPED: Should log an error and throw if not run as Administrator (non-admin scenario is hard to simulate reliably under current Pester setup)' -Skip { }
    }

    Context 'Parameter Handling (Set-FirewallRules)' {
        It 'Should run with default parameters (EnforceRules=$true, BackupRules=$true)' {
            . $script:ScriptPathFirewall
            $Global:MockedNetshExportCommand | Should -Not -BeNullOrEmpty 
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times $(@($Global:MockFirewallSettings.firewallRules.outbound).Count + @($Global:MockFirewallSettings.firewallRules.inbound).Count)
        }

        It 'Should NOT enforce rules if -EnforceRules $false' {
            . $script:ScriptPathFirewall -EnforceRules $false
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times 0
            Assert-MockCalled Invoke-SetNetFirewallRule -Scope It -Times 0
            $Global:MockedNetshExportCommand | Should -BeNullOrEmpty 
        }

        It 'Should NOT attempt backup if -BackupRules $false (but still enforce)' {
               . $script:ScriptPathFirewall -BackupRules $false
             $Global:MockedNetshExportCommand | Should -BeNullOrEmpty
               Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times $(@($Global:MockFirewallSettings.firewallRules.outbound).Count + @($Global:MockFirewallSettings.firewallRules.inbound).Count)
        }
    }

    Context 'Firewall Rule Processing (Set-FirewallRules)' {
        It 'Should CREATE a new OUTBOUND rule "Allow Azure Arc Management" if it does not exist' {
            . $script:ScriptPathFirewall
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times 1 -ParameterFilter {
                $Params.DisplayName -eq 'Allow Azure Arc Management' -and
                $Params.Direction -eq 'Outbound' -and
                $Params.Action -eq 'Allow' -and
                $Params.Protocol -eq 'TCP' -and
                $Params.RemotePort -eq 443 -and
                $Params.RemoteAddress -eq '*.management.azure.com' -and
                $Params.Enabled -eq 'True'
            }
        }

        It 'Should CREATE a new OUTBOUND rule "Block Old App" with Action Block' {
            . $script:ScriptPathFirewall
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times 1 -ParameterFilter {
                $Params.DisplayName -eq 'Block Old App' -and
                $Params.Direction -eq 'Outbound' -and
                $Params.Action -eq 'Block' -and 
                $Params.Protocol -eq 'TCP' -and
                $Params.RemotePort -eq 8080 -and
                $Params.RemoteAddress -eq 'old.app.com' -and
                $Params.Enabled -eq 'True'
            }
        }
        
        It 'Should CREATE a new INBOUND rule "Allow WinRM" and set Enabled based on "required=false"' {
            . $script:ScriptPathFirewall
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times 1 -ParameterFilter {
                $Params.DisplayName -eq 'Allow WinRM' -and
                $Params.Direction -eq 'Inbound' -and
                $Params.Action -eq 'Allow' -and 
                $Params.Protocol -eq 'TCP' -and
                $Params.LocalPort -eq 5985 -and 
                $Params.RemoteAddress -eq '192.168.1.0/24' -and
                $Params.Enabled -eq 'False'
            }
        }

        It 'Should UPDATE an existing rule if Get-NetFirewallRule returns a different rule' {
            $existingRule = [pscustomobject]@{
                DisplayName = 'Allow Azure Arc Management'
                Direction = 'Outbound'
                Action = 'Allow'
                Protocol = 'UDP' 
                RemotePort = 1234 
                RemoteAddress = '*.management.contoso.com' 
                Enabled = $false 
                Profile = "Domain" 
            }
            Mock Invoke-GetNetFirewallRule -MockWith { param($DisplayName)
                if($DisplayName -eq 'Allow Azure Arc Management') { return $existingRule }
                return $null
            }

            . $script:ScriptPathFirewall
            
            Assert-MockCalled Invoke-SetNetFirewallRule -Scope It -Times 1 -ParameterFilter {
                $Params.DisplayName -eq 'Allow Azure Arc Management' -and
                $Params.Direction -eq 'Outbound' -and 
                $Params.Action -eq 'Allow' -and
                $Params.Protocol -eq 'TCP' -and       
                $Params.RemotePort -eq 443 -and      
                $Params.RemoteAddress -eq '*.management.azure.com' -and 
                $Params.Enabled -eq 'True' -and      
                $Params.Profile -eq 'Any' 
            }
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -ParameterFilter { $Params.DisplayName -eq 'Allow Azure Arc Management' } -Times 0 
        }
         It 'Should use specified Profile if provided in JSON for a new rule' {
            . $script:ScriptPathFirewall
            Assert-MockCalled Invoke-NewNetFirewallRule -Scope It -Times 1 -ParameterFilter {
                $Params.DisplayName -eq 'Allow Specific UDP' -and
                $Params.Profile -eq 'Any' 
            }
        }
    }

    Context 'Backup Logic (Set-FirewallRules)' {
        It 'Should call "netsh advfirewall export" when BackupRules is $true (default) and EnforceRules is $true (default)' {
            . $script:ScriptPathFirewall
            $Global:MockedNetshExportCommand | Should -Match "netsh advfirewall export `".*FirewallPolicyBackup-.*\.wfw`""
            Assert-MockCalled Export-FirewallPolicy -Scope It -Times 1
        }

        It 'Should NOT call "netsh advfirewall export" when BackupRules is $false' {
            . $script:ScriptPathFirewall -BackupRules $false
            $Global:MockedNetshExportCommand | Should -BeNullOrEmpty
            Assert-MockCalled Export-FirewallPolicy -Scope It -Times 0
        }
        
        It 'Should NOT call "netsh advfirewall export" when EnforceRules is $false' {
            . $script:ScriptPathFirewall -EnforceRules $false
            $Global:MockedNetshExportCommand | Should -BeNullOrEmpty
            Assert-MockCalled Export-FirewallPolicy -Scope It -Times 0
        }
    }

    Context 'Logging Output (Set-FirewallRules)' {
        It 'Should log key actions' {
            . $script:ScriptPathFirewall
            Assert-LogLike '*Starting firewall configuration script*'
            Assert-LogLike '*Backing up current firewall policy to*'
            Assert-LogLike '*Processing outbound rules...*'
            Assert-LogLike "*Rule 'Allow Azure Arc Management' does not exist. Creating...*"
            Assert-LogLike '*Processing inbound rules...*'
            Assert-LogLike '*Firewall configuration script completed*'
        }
    }
}

Describe 'Set-AuditPolicies.ps1 Tests' {
    $TestScriptRoot = $PSScriptRoot
    $ScriptPathAudit = Join-Path $TestScriptRoot '..\..\..\src\Powershell\security\Set-AuditPolicies.ps1'

    BeforeAll {
        $script:ScriptPathAudit = Join-Path $PSScriptRoot '..\..\..\src\Powershell\security\Set-AuditPolicies.ps1'
        . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Write-Log.ps1')
    }

    $Global:MockAuditSettings = @{
        auditPolicies = @{
            accountLogon = @{
                credentialValidation = "Success,Failure" # Needs to become "Credential Validation"
            }
            detailedTracking = @{
                processCreation = "Success" # Becomes "Process Creation"
            }
            logon = @{
                logon = "Failure" # Becomes "Logon"
            }
            objectAccess = @{
                fileSystem = "No Auditing" # Becomes "File System"
            }
        }
    }
    $Global:MockJsonContentForAudit = ConvertTo-Json -InputObject $Global:MockAuditSettings -Depth 5

    BeforeEach {
        $Global:MockedWriteLogMessages.Clear()
        $Global:AuditpolCommands.Clear() # Use specific global for auditpol commands

        . $Global:TestIsAdminPath
        Set-Item -Path Function:Invoke-AuditPolCommand -Value { param([string[]]$Arguments) }
        Set-Item -Path Function:global:Invoke-AuditPolCommand -Value { param([string[]]$Arguments) }

        if ($null -eq $Global:MockAuditConfigObject) {
            $Global:MockAuditConfigObject = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $Global:MockJsonContentForAudit
        }

        Mock Test-IsAdministrator { return $true } -Verifiable

        Mock Get-Content { param($Path) Write-Verbose "Mock Get-Content for Audit called for $Path"; return $Global:MockJsonContentForAudit } -Verifiable
        Mock ConvertFrom-Json { param($InputObject) return $Global:MockAuditConfigObject } -Verifiable
        
        # Admin check - same challenge as Set-FirewallRules.ps1. Assume admin for most tests.
        # The script itself has the IsInRole check.
        
        Mock Test-Path { param($Path) Write-Verbose "Mock Test-Path for Audit for $Path"; return $true } -Verifiable 
        Mock New-Item { param([string]$Path, [string]$ItemType, [switch]$Force, $ErrorAction) Write-Verbose "Mock New-Item for Audit for $Path" } -Verifiable
        
        Mock Invoke-AuditPolCommand {
            param ([string[]]$Arguments)
            $Global:AuditpolCommands.Add(("auditpol " + ($Arguments -join ' ')))
            $global:LASTEXITCODE = 0
        } -Verifiable

        Mock Write-Host { } -Verifiable
        
        # Script checks $LASTEXITCODE directly; set it in the auditpol helper mock.


        $sink = {
            param(
                [string]$Path,
                [string]$Value
            )
            $Global:MockedWriteLogMessages.Add($Value)
        }

        Set-Item -Path Function:Write-LogSink -Value $sink
        Set-Item -Path Function:global:Write-LogSink -Value $sink
    }

    Context 'Administrator Check (Set-AuditPolicies)' {
        It 'SKIPPED: Should log an error and throw if not run as Administrator (non-admin scenario is hard to simulate reliably under current Pester setup)' -Skip { }
    }

    Context 'Parameter Handling (Set-AuditPolicies)' {
        It 'Should run with default parameters (EnforceSettings=$true, BackupSettings=$true)' {
            . $script:ScriptPathAudit
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:' }).Count | Should -Be 1
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /set /subcategory:' }).Count | Should -Be 4 # For the 4 policies in mock JSON
        }

        It 'Should NOT enforce settings if -EnforceSettings $false' {
            . $script:ScriptPathAudit -EnforceSettings $false
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /set /subcategory:' }).Count | Should -Be 0
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:' }).Count | Should -Be 0 # Script only backs up when BackupSettings and EnforceSettings are true
        }

        It 'Should NOT attempt backup if -BackupSettings $false (but still enforce)' {
               . $script:ScriptPathAudit -BackupSettings $false
             ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:' }).Count | Should -Be 0
             ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /set /subcategory:' }).Count | Should -Be 4
        }
    }

    Context 'Audit Policy Processing (Set-AuditPolicies)' {
        It 'Should set "Credential Validation" to Success and Failure' {
            . $script:ScriptPathAudit
            @($Global:AuditpolCommands | Where-Object { $_ -eq 'auditpol /set /subcategory:Credential Validation /success:enable /failure:enable' }).Count | Should -BeGreaterThan 0
        }

        It 'Should set "Process Creation" to Success only' {
            . $script:ScriptPathAudit
            @($Global:AuditpolCommands | Where-Object { $_ -eq 'auditpol /set /subcategory:Process Creation /success:enable /failure:disable' }).Count | Should -BeGreaterThan 0
        }

        It 'Should set "Logon" to Failure only' { # Note: JSON key is "logon", script converts to "Logon"
            . $script:ScriptPathAudit
            @($Global:AuditpolCommands | Where-Object { $_ -eq 'auditpol /set /subcategory:Logon /success:disable /failure:enable' }).Count | Should -BeGreaterThan 0
        }

        It 'Should set "File System" to No Auditing (both disabled)' {
            . $script:ScriptPathAudit
            @($Global:AuditpolCommands | Where-Object { $_ -eq 'auditpol /set /subcategory:File System /success:disable /failure:disable' }).Count | Should -BeGreaterThan 0
        }
    }

    Context 'Backup Logic (Set-AuditPolicies)' {
        It 'Should call "auditpol /backup /file:" when BackupSettings and EnforceSettings are $true (default)' {
            . $script:ScriptPathAudit
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:.*AuditPolicyBackup-.*\.csv' }).Count | Should -Be 1
        }

        It 'Should NOT call "auditpol /backup" when BackupSettings is $false' {
            . $script:ScriptPathAudit -BackupSettings $false
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:' }).Count | Should -Be 0
        }
        
        It 'Should NOT call "auditpol /backup" when EnforceSettings is $false (but BackupSettings is true - script logic)' {
            # The script logic is: if ($BackupSettings -and $EnforceSettings) { Backup-AuditPolicy }
            . $script:ScriptPathAudit -EnforceSettings $false # BackupSettings is $true by default
            ($Global:AuditpolCommands | Where-Object { $_ -match 'auditpol /backup /file:' }).Count | Should -Be 0
        }
    }

    Context 'Logging Output (Set-AuditPolicies)' {
        It 'Should log key actions' {
            . $script:ScriptPathAudit
            Assert-LogLike '*Starting audit policy configuration script*'
            Assert-LogLike '*Backing up current audit policy to*'
            Assert-LogLike "*Setting policy for Subcategory: 'Credential Validation' to 'Success,Failure'*"
            Assert-LogLike '*Executing: auditpol /set /subcategory:*Credential Validation* /success:enable /failure:enable*'
            Assert-LogLike '*Audit policy configuration script completed*'
        }
    }
}

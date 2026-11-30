<#
.SYNOPSIS
Compares the local machine's registry, service, firewall and audit-policy settings with a drift baseline.

.DESCRIPTION
The function form of Validation/Test-ConfigurationDrift.ps1, loaded by the module so that
Start-ArcTroubleshooter's drift step can call it (AR-12). It reads the local machine only: any
other ServerName returns Status 'NotSupported' without reading anything. It logs through
Write-Log (the framework log), not a fixed ProgramData file.

.PARAMETER ServerName
The machine to check. Only the local machine ($env:COMPUTERNAME, 'localhost' or '.') is checked.

.PARAMETER BaselinePath
Optional JSON baseline with registryChecks, serviceChecks, firewallChecks and auditPolicies
(see tests/Powershell/fixtures/drift_baseline.json). Missing or unreadable: built-in checks.

.OUTPUTS
Hashtable: ServerName, Timestamp, Status ('NotSupported', 'Compliant', 'Drifted' or 'Error'),
DriftDetected ($null when not checked), DriftDetails (one row per check) and Details (a summary).
#>
function Test-ConfigurationDrift {
    [CmdletBinding()]
    param (
        [Parameter()]
        [string]$ServerName = $env:COMPUTERNAME,
        [Parameter()]
        [string]$BaselinePath,
        [Parameter()]
        [switch]$SkipRegistryChecks,
        [Parameter()]
        [switch]$SkipServiceChecks,
        [Parameter()]
        [switch]$SkipFirewallChecks,
        [Parameter()]
        [switch]$SkipAuditPolicyChecks
    )

    $component = 'Test-ConfigurationDrift'
    if (@($env:COMPUTERNAME, 'localhost', '.') -notcontains $ServerName) {
        $message = 'Configuration drift checks read the local machine only; remote servers are not supported.'
        Write-Log -Message "${message} Server: $ServerName" -Level 'WARNING' -Component $component
        return @{
            ServerName = $ServerName
            Timestamp = Get-Date
            Status = 'NotSupported'
            DriftDetected = $null
            DriftDetails = @()
            Details = $message
        }
    }

    try {
        Write-Log -Message "Starting the configuration drift check on $ServerName." -Level 'INFO' -Component $component
        try {
            $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
            if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                Write-Log -Message 'Running without Administrator privileges; some checks may report NOT_FOUND_OR_ERROR.' -Level 'WARNING' -Component $component
            }
        } catch {
            Write-Log -Message "Could not determine Administrator privileges: $($_.Exception.Message)" -Level 'WARNING' -Component $component
        }

        $baseline = @{ registryChecks = @(); serviceChecks = @(); firewallChecks = @(); auditPolicies = @() }
        if (-not [string]::IsNullOrWhiteSpace($BaselinePath)) {
            try {
                $content = Get-Content -LiteralPath $BaselinePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                # Property reads, not dot-reads: the module runs under StrictMode, where reading an
                # absent property throws.
                foreach ($section in @($baseline.Keys)) {
                    $property = $content.PSObject.Properties[$section]
                    if ($null -ne $property -and $null -ne $property.Value) { $baseline[$section] = @($property.Value) }
                }
                Write-Log -Message "Baseline loaded from '$BaselinePath'." -Level 'INFO' -Component $component
            } catch {
                Write-Log -Message "Failed to load baseline '$BaselinePath'; using the built-in checks. Error: $($_.Exception.Message)" -Level 'WARNING' -Component $component
            }
        }

        if ($baseline.registryChecks.Count -eq 0) {
            $baseline.registryChecks = @(
                @{ Path = 'HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319'; Name = 'SchUseStrongCrypto'; Expected = 1 },
                @{ Path = 'HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319'; Name = 'SystemDefaultTlsVersions'; Expected = 1 },
                @{ Path = 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NETFramework\v4.0.30319'; Name = 'SchUseStrongCrypto'; Expected = 1 },
                @{ Path = 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\.NETFramework\v4.0.30319'; Name = 'SystemDefaultTlsVersions'; Expected = 1 }
            )
        }
        if ($baseline.serviceChecks.Count -eq 0) {
            $baseline.serviceChecks = @(
                @{ Name = 'himds'; StartupType = 'Automatic'; State = 'Running' },
                @{ Name = 'AzureMonitorAgent'; StartupType = 'Automatic'; State = 'Running' },
                @{ Name = 'GCService'; StartupType = 'Automatic'; State = 'Running' }
            )
        }
        if ($baseline.firewallChecks.Count -eq 0) {
            $baseline.firewallChecks = @(
                @{ Name = 'Azure Arc Management'; Enabled = $true; Direction = 'Outbound'; Action = 'Allow' },
                @{ Name = 'Azure Monitor'; Enabled = $true; Direction = 'Outbound'; Action = 'Allow' }
            )
        }
        if ($baseline.auditPolicies.Count -eq 0) {
            $baseline.auditPolicies = @(
                @{ Name = 'Process Creation'; Setting = 'Success' },
                @{ Name = 'Credential Validation'; Setting = 'Success and Failure' }
            )
        }

        $details = [System.Collections.Generic.List[object]]::new()

        if (-not $SkipRegistryChecks) {
            foreach ($check in $baseline.registryChecks) {
                $path = Get-ConfigurationDriftValue $check 'Path'
                $name = Get-ConfigurationDriftValue $check 'Name'
                try {
                    $current = (Get-ItemProperty -Path $path -Name $name -ErrorAction Stop).PSObject.Properties[$name].Value
                } catch {
                    $current = 'NOT_FOUND_OR_ERROR'
                }
                $details.Add((ConvertTo-ConfigurationDriftDetail 'Registry' $path $name (Get-ConfigurationDriftValue $check 'Expected') $current))
            }
        }

        if (-not $SkipServiceChecks) {
            foreach ($check in $baseline.serviceChecks) {
                $name = Get-ConfigurationDriftValue $check 'Name'
                # Per check: a failing read (e.g. an entry without Name) marks this service only.
                try {
                    $service = Get-Service -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
                } catch {
                    $service = $null
                }
                # A service object's start mode is StartType (the baseline calls it StartupType).
                $currentStartup = if ($null -eq $service) { 'NOT_FOUND_OR_ERROR' } else { Get-ConfigurationDriftValue $service 'StartType' }
                $currentState = if ($null -eq $service) { 'NOT_FOUND_OR_ERROR' } else { Get-ConfigurationDriftValue $service 'Status' }
                $expectedStartup = Get-ConfigurationDriftValue $check 'StartupType'
                $expectedState = Get-ConfigurationDriftValue $check 'State'
                if ($null -ne $expectedStartup) { $details.Add((ConvertTo-ConfigurationDriftDetail 'Service' $name 'StartupType' $expectedStartup $currentStartup)) }
                if ($null -ne $expectedState) { $details.Add((ConvertTo-ConfigurationDriftDetail 'Service' $name 'State' $expectedState $currentState)) }
            }
        }

        if (-not $SkipFirewallChecks) {
            foreach ($check in $baseline.firewallChecks) {
                $name = Get-ConfigurationDriftValue $check 'Name'
                # Per rule, as the script did: a failing read (no NetSecurity module, a CIM error)
                # marks this rule only instead of turning the whole result into Status 'Error'.
                try {
                    $rule = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Select-Object -First 1
                } catch {
                    $rule = $null
                }
                foreach ($property in @('Enabled', 'Direction', 'Action')) {
                    $current = if ($null -eq $rule) { 'NOT_FOUND_OR_ERROR' } else { Get-ConfigurationDriftValue $rule $property }
                    $details.Add((ConvertTo-ConfigurationDriftDetail 'Firewall' $name $property (Get-ConfigurationDriftValue $check $property) $current))
                }
            }
        }

        if (-not $SkipAuditPolicyChecks) {
            $settings = @{}
            try {
                # auditpol /r is CSV: Machine Name, Policy Target, Subcategory, Subcategory GUID,
                # Inclusion Setting, Exclusion Setting.
                foreach ($row in @(Get-ConfigurationDriftAuditPolicy | ConvertFrom-Csv)) {
                    $settings[[string](Get-ConfigurationDriftValue $row 'Subcategory')] = [string](Get-ConfigurationDriftValue $row 'Inclusion Setting')
                }
            } catch {
                Write-Log -Message "Failed to read the audit policy: $($_.Exception.Message)" -Level 'ERROR' -Component $component
            }
            foreach ($check in $baseline.auditPolicies) {
                $name = [string](Get-ConfigurationDriftValue $check 'Name')
                $current = if ($settings.ContainsKey($name)) { $settings[$name] } else { 'NOT_FOUND_OR_ERROR' }
                # auditpol says "Success and Failure"; baselines may write "Success,Failure" (as the
                # script normalised both sides).
                $expected = [string](Get-ConfigurationDriftValue $check 'Setting') -replace ' and ', ','
                $details.Add((ConvertTo-ConfigurationDriftDetail 'AuditPolicy' $name 'Setting' $expected ($current -replace ' and ', ',')))
            }
        }

        $drifted = @($details | Where-Object { $_.Status -eq 'Drifted' })
        $status = if ($drifted.Count -gt 0) { 'Drifted' } else { 'Compliant' }
        Write-Log -Message "Configuration drift check completed: $($drifted.Count) of $($details.Count) checks drifted." -Level 'INFO' -Component $component
        return @{
            ServerName = $ServerName
            Timestamp = Get-Date
            Status = $status
            DriftDetected = $drifted.Count -gt 0
            DriftDetails = $details.ToArray()
            Details = "$($drifted.Count) of $($details.Count) checks drifted."
        }
    } catch {
        Write-Log -Message "Configuration drift check failed: $($_.Exception.Message)" -Level 'ERROR' -Component $component
        return @{
            ServerName = $ServerName
            Timestamp = Get-Date
            Status = 'Error'
            DriftDetected = $true
            DriftDetails = @()
            Details = "Configuration drift check failed: $($_.Exception.Message)"
        }
    }
}

# A key or property of a baseline entry, service, rule or CSV row; $null when absent (StrictMode-safe).
function Get-ConfigurationDriftValue {
    param ($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function ConvertTo-ConfigurationDriftDetail {
    param ([string]$Category, [string]$Item, [string]$Property, $ExpectedValue, $CurrentValue)
    $expected = [string]$ExpectedValue
    $current = [string]$CurrentValue
    [PSCustomObject]@{
        Category = $Category
        Item = $Item
        Property = $Property
        ExpectedValue = $expected
        CurrentValue = $current
        Status = if ($expected -eq $current) { 'Compliant' } else { 'Drifted' }
    }
}

# The local audit policy as auditpol's CSV lines (a function so tests can mock it).
function Get-ConfigurationDriftAuditPolicy {
    auditpol.exe /get /category:* /r
}

<#
.SYNOPSIS
Checks that a server is configured to use TLS 1.2 for outgoing connections.

.DESCRIPTION
Reads, on the target server, the Schannel TLS 1.2 client values Enabled and
DisabledByDefault and the .NET Framework 4 values SchUseStrongCrypto and
SystemDefaultTlsVersions, then judges them on this computer. The check passes only when:
  - Enabled is not set, or is a DWORD other than 0;
  - DisabledByDefault is not set, or is the DWORD 0;
  - SchUseStrongCrypto and SystemDefaultTlsVersions are both the DWORD 1, the values the
    drift baseline requires.
An unset Schannel value means the operating system default, which enables the TLS 1.2
client on Windows Server 2012 and later; older systems are refused by the operating
system check in Test-ArcPrerequisites, not here.
The function reads only. Once its parameters bind, it never throws: a server that cannot
be read fails the check.

.PARAMETER ServerName
Target server to read the settings from.

.OUTPUTS
Hashtable with Success (bool), Version ('TLS 1.2' when the Schannel values leave the
TLS 1.2 client usable, else $null) and Details (one entry per value read).

.EXAMPLE
Test-TLSConfiguration -ServerName 'SERVER01'
#>
function Test-TLSConfiguration {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName
    )

    $result = @{
        Success = $false
        Version = $null
        Details = ''
    }

    $schannelKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\TLS 1.2\Client'
    $dotNetKey = 'HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319'
    $names = 'Enabled', 'DisabledByDefault', 'SchUseStrongCrypto', 'SystemDefaultTlsVersions'

    try {
        $raw = Invoke-Command -ComputerName $ServerName -ErrorAction Stop -ArgumentList $schannelKey, $dotNetKey -ScriptBlock {
            param([string]$SchannelKey, [string]$NetKey)
            $values = [ordered]@{}
            foreach ($entry in @(
                    @{ Key = $SchannelKey; Names = @('Enabled', 'DisabledByDefault') },
                    @{ Key = $NetKey; Names = @('SchUseStrongCrypto', 'SystemDefaultTlsVersions') })) {
                # A missing key means nothing is set under it; any other read error stops here.
                try {
                    $key = Get-Item -LiteralPath $entry.Key -ErrorAction Stop
                }
                catch [System.Management.Automation.ItemNotFoundException] {
                    $key = $null
                }
                foreach ($name in $entry.Names) {
                    $present = ($null -ne $key) -and (@($key.GetValueNames()) -contains $name)
                    $values[$name] = if ($present) { $key.GetValue($name) } else { $null }
                    $values["${name}Kind"] = if ($present) { [string]$key.GetValueKind($name) } else { $null }
                }
            }
            [pscustomobject]$values
        }
    }
    catch {
        $result.Details = "TLS settings could not be read from ${ServerName}: $($_.Exception.Message)"
        return $result
    }

    # Exactly one object carrying every value and its kind; remoting may add its own properties.
    $items = @($raw)
    $reading = if ($items.Count -eq 1) { $items[0] } else { $null }
    $present = if ($null -ne $reading) { @($reading.PSObject.Properties.Name) } else { @() }
    foreach ($name in $names) {
        if ($present -notcontains $name -or $present -notcontains "${name}Kind") {
            $result.Details = "TLS settings from $ServerName had an unexpected shape."
            return $result
        }
    }

    $ok = @{}
    $findings = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $names) {
        $value = $reading.$name
        $kind = $reading."${name}Kind"
        $isSet = -not [string]::IsNullOrEmpty($kind)
        $isDword = $kind -ceq 'DWord'
        switch ($name) {
            'Enabled' { $ok[$name] = (-not $isSet) -or ($isDword -and $value -ne 0); $reason = 'TLS 1.2 is disabled for clients' }
            'DisabledByDefault' { $ok[$name] = (-not $isSet) -or ($isDword -and $value -eq 0); $reason = 'TLS 1.2 is off unless an application asks for it' }
            default { $ok[$name] = $isDword -and $value -eq 1; $reason = 'expected the DWORD 1' }
        }
        $shown = if ($isSet) { "$value ($kind)" } else { 'not set' }
        $verdict = if ($ok[$name]) { 'OK' } else { $reason }
        $findings.Add("${name}: $shown, $verdict")
    }

    $result.Success = $ok.Enabled -and $ok.DisabledByDefault -and $ok.SchUseStrongCrypto -and $ok.SystemDefaultTlsVersions
    if ($ok.Enabled -and $ok.DisabledByDefault) {
        $result.Version = 'TLS 1.2'
    }
    $result.Details = $findings -join '; '
    return $result
}

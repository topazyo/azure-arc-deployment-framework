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
The remote read uses cmdlets and operators only, so it also runs on an endpoint in
ConstrainedLanguage mode. It reads only the four named values, so another value in either
key that the provider cannot read, such as a REG_DWORD holding 8 bytes, does not stop it.
A value's kind comes from the type the registry provider returns, which shows a DWORD with
the high bit set as its unsigned value (0xffffffff as 4294967295).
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
            # Cmdlets and operators only: a ConstrainedLanguage endpoint refuses RegistryKey
            # method calls and conversions such as [pscustomobject]$values.
            $values = [ordered]@{}
            foreach ($entry in @(
                    @{ Key = $SchannelKey; Names = @('Enabled', 'DisabledByDefault') },
                    @{ Key = $NetKey; Names = @('SchUseStrongCrypto', 'SystemDefaultTlsVersions') })) {
                # A missing key means nothing is set under it; any other read error stops here.
                # -ErrorAction Stop makes the missing key a terminating error the catch can see.
                try {
                    $key = Get-Item -LiteralPath $entry.Key -ErrorAction Stop
                }
                catch [System.Management.Automation.ItemNotFoundException] {
                    $key = $null
                }
                # The names of the values the key holds, read without their data.
                $setNames = if ($null -ne $key) { @($key.Property) } else { @() }
                foreach ($name in $entry.Names) {
                    $value = $null
                    $kind = $null
                    if ($setNames -contains $name) {
                        # Only this value: reading the whole key fails on a value the provider
                        # cannot read, such as a REG_DWORD holding 8 bytes.
                        $read = Get-ItemProperty -LiteralPath $entry.Key -Name $name -ErrorAction Stop
                        # Assigned directly: an if-expression would unroll a one-element array.
                        $value = $read.$name
                        # The registry provider returns a DWORD or QWORD with the high bit set as
                        # UInt32 or UInt64. A type not listed here, or a value .NET reads as $null,
                        # gets 'Unknown', never $null: a $null kind would read as not set.
                        $kind = if ($value -is [int] -or $value -is [uint32]) { 'DWord' }
                        elseif ($value -is [long] -or $value -is [uint64]) { 'QWord' }
                        elseif ($value -is [string]) { 'String' }
                        elseif ($value -is [string[]]) { 'MultiString' }
                        elseif ($value -is [byte[]]) { 'Binary' }
                        else { 'Unknown' }
                    }
                    $values[$name] = $value
                    $values["${name}Kind"] = $kind
                }
            }
            New-Object -TypeName PSObject -Property $values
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

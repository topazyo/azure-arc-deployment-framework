<#
.SYNOPSIS
Reads one Windows service's state on a target computer through CIM.

.DESCRIPTION
Queries Win32_Service with Get-CimInstance, which works on Windows PowerShell 5.1 and
PowerShell 7; Get-Service has no -ComputerName on PowerShell 7 and, without it, reads the
local machine (AR-59). A ServerName that is not this computer ($env:COMPUTERNAME,
'localhost' or '.') is always passed as -ComputerName, so a remote read never falls back
to the local machine; it uses WinRM (WS-Management). A local name queries this computer
without -ComputerName, so it does not need WinRM.

Returns $null when the service does not exist and throws when the query fails, so a
caller can tell an absent service from one it could not read. The result uses
Get-Service's names: Status (Running, Stopped, StartPending, ...), StartType (Automatic,
Manual, Disabled, Boot, System) and DisplayName.

.PARAMETER ServerName
Target computer.

.PARAMETER Name
Service name (not the display name).

.OUTPUTS
PSCustomObject, or $null when the service does not exist.

.EXAMPLE
Get-RemoteServiceStatus -ServerName 'SERVER01' -Name 'himds'
#>
function Get-RemoteServiceStatus {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ServerName,
        [Parameter(Mandatory)]
        # Interpolated into a WQL filter: no quote or backslash can reach it. \z, not $: $ also
        # matches before a final newline.
        [ValidatePattern('^[A-Za-z0-9_.-]+\z')]
        [string]$Name
    )

    $remoteParams = @{}
    if (@($env:COMPUTERNAME, 'localhost', '.') -notcontains $ServerName) {
        $remoteParams.ComputerName = $ServerName
    }

    $service = @(Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction Stop @remoteParams) |
        Select-Object -First 1
    if ($null -eq $service) {
        return $null
    }

    # Read null-safely: the module runs under StrictMode, where a missing property throws.
    $properties = $service.PSObject.Properties
    $state = if ($null -ne $properties['State']) { [string]$properties['State'].Value } else { '' }
    $startMode = if ($null -ne $properties['StartMode']) { [string]$properties['StartMode'].Value } else { '' }
    return [PSCustomObject]@{
        Name = if ($null -ne $properties['Name']) { [string]$properties['Name'].Value } else { $Name }
        DisplayName = if ($null -ne $properties['DisplayName']) { [string]$properties['DisplayName'].Value } else { $null }
        # Win32_Service spells states with a space ('Start Pending'); Get-Service does not.
        Status = $state -replace ' ', ''
        StartType = if ($startMode -eq 'Auto') { 'Automatic' } else { $startMode }
    }
}

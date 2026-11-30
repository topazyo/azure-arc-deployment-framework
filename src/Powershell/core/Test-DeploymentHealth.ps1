<#
.SYNOPSIS
Validates deployment health for Arc and optional AMA components.

.DESCRIPTION
Checks Arc agent status and connectivity and, when requested, validates AMA
service state, log ingestion, and data-collection-rule association before
returning an overall success result. An AMA probe that cannot run fails closed:
its component reports Status $false with "NotValidated: <message>". The module
does not provide the log ingestion and DCR association probes yet, so -ValidateAMA
reports Success $false until they exist.

.PARAMETER ServerName
Target server to validate.

.PARAMETER ValidateAMA
Includes AMA-related checks in the health evaluation.

.OUTPUTS
PSCustomObject

.EXAMPLE
Test-DeploymentHealth -ServerName 'SERVER01' -ValidateAMA
#>
function Test-DeploymentHealth {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [switch]$ValidateAMA
    )

    begin {
        $healthStatus = @{
            ServerName = $ServerName
            Timestamp = Get-Date
            Components = @()
            Success = $false
        }
    }

    process {
        try {
            # Probe results may omit Status, Success or Details; under the module's StrictMode a
            # dot-read of a missing key throws, so every read goes through Get-HealthProbeValue.

            # Check Arc Agent Status
            $arcStatus = Get-ArcAgentStatus -ServerName $ServerName
            $arcStatusText = Get-HealthProbeValue -InputObject $arcStatus -Name 'Status'
            $arcStatusValue = if ($null -ne $arcStatusText) { $arcStatusText -eq 'Connected' } else { [bool](Get-HealthProbeValue -InputObject $arcStatus -Name 'Success') }
            $healthStatus.Components += @{
                Name = "ArcAgent"
                Status = $arcStatusValue
                Details = Get-HealthProbeValue -InputObject $arcStatus -Name 'Details'
                Critical = $true
            }

            # Check Arc Connection
            $arcConnection = Test-ArcConnection -ServerName $ServerName
            $arcConnectionText = Get-HealthProbeValue -InputObject $arcConnection -Name 'Status'
            $arcConnectionValue = if ($null -ne $arcConnectionText) { [bool]$arcConnectionText } else { [bool](Get-HealthProbeValue -InputObject $arcConnection -Name 'Success') }
            $healthStatus.Components += @{
                Name = "ArcConnectivity"
                Status = $arcConnectionValue
                Details = Get-HealthProbeValue -InputObject $arcConnection -Name 'Details'
                Critical = $true
            }

            if ($ValidateAMA) {
                # Check AMA Service
                $serviceParams = @{ Name = "AzureMonitorAgent" }
                if ((Get-Command Get-Service).Parameters.ContainsKey("ComputerName")) {
                    $serviceParams["ComputerName"] = $ServerName
                }

                # A probe that cannot run fails closed (AR-57).
                try {
                    $amaService = Get-Service @serviceParams -ErrorAction Stop
                    $amaServiceState = Get-HealthProbeValue -InputObject $amaService -Name 'Status'
                    $amaServiceStatus = "$amaServiceState" -eq 'Running'
                    $amaServiceDetails = "Service Status: $amaServiceState"
                }
                catch {
                    $amaServiceStatus = $false
                    $amaServiceDetails = "NotValidated: $($_.Exception.Message)"
                }
                $healthStatus.Components += @{
                    Name = "AMAService"
                    Status = $amaServiceStatus
                    Details = $amaServiceDetails
                    Critical = $true
                }

                # Check Data Collection
                # The module does not load Test-LogIngestion, and the real one also requires
                # -WorkspaceId, which this call does not pass, so this reports NotValidated.
                try {
                    $dataCollection = Test-LogIngestion -ServerName $ServerName
                    $dataCollectionStatus = (Get-HealthProbeValue -InputObject $dataCollection -Name 'Status') -eq 'Healthy'
                    $dataCollectionDetails = Get-HealthProbeValue -InputObject $dataCollection -Name 'Details'
                }
                catch {
                    $dataCollectionStatus = $false
                    $dataCollectionDetails = "NotValidated: $($_.Exception.Message)"
                }
                $healthStatus.Components += @{
                    Name = "DataCollection"
                    Status = $dataCollectionStatus
                    Details = $dataCollectionDetails
                    Critical = $true
                }

                # Check DCR Association
                # Nothing defines Get-DataCollectionRuleAssociation yet, so this reports NotValidated.
                try {
                    $dcrStatus = Get-DataCollectionRuleAssociation -ServerName $ServerName
                    $dcrStatusValue = (Get-HealthProbeValue -InputObject $dcrStatus -Name 'Status') -eq 'Enabled'
                    $dcrStatusDetails = Get-HealthProbeValue -InputObject $dcrStatus -Name 'Details'
                }
                catch {
                    $dcrStatusValue = $false
                    $dcrStatusDetails = "NotValidated: $($_.Exception.Message)"
                }
                $healthStatus.Components += @{
                    Name = "DCRAssociation"
                    Status = $dcrStatusValue
                    Details = $dcrStatusDetails
                    Critical = $true
                }
            }

            # Calculate overall health
            # @(...) keeps the count right for zero or one failing component under StrictMode.
            $criticalComponents = @($healthStatus.Components | Where-Object { $_.Critical })
            $healthStatus.Success = @($criticalComponents | Where-Object { -not $_.Status }).Count -eq 0
        }
        catch {
            $healthStatus.Success = $false
            $healthStatus.Error = $_.Exception.Message
            Write-Log -Message "Deployment health check failed: $($_.Exception.Message)" -Level Error -Component 'Test-DeploymentHealth'
            Write-Verbose "Deployment health check failed: $($_.Exception.Message)"
        }
    }

    end {
        return [PSCustomObject]$healthStatus
    }
}

<#
.SYNOPSIS
Reads one value from a health probe result without failing under StrictMode.

.DESCRIPTION
Returns the named key of a dictionary or the named property of an object, or $null
when the result is $null or does not carry that name. A dot-read of a missing key
throws under Set-StrictMode -Version Latest, even on a hashtable.

.PARAMETER InputObject
The probe result: a hashtable, a PSCustomObject, any other object, or $null.

.PARAMETER Name
The key or property name to read.
#>
function Get-HealthProbeValue {
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowNull()]
        $InputObject,
        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    # The leading commas return an array value whole instead of unrolling it. A dictionary's
    # indexer returns $null for a missing key, also under StrictMode; only a dot-read throws.
    if ($InputObject -is [System.Collections.IDictionary]) {
        return , $InputObject[$Name]
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) {
        return , $property.Value
    }
    return $null
}
<#
.SYNOPSIS
Deploys the Azure Arc agent and optional AMA dependencies to a server.

.DESCRIPTION
Coordinates prerequisite validation, backup handling, Arc agent installation, and
optional AMA deployment while recording step-by-step deployment state for the
target server.

The Arc agent installation is not implemented in Cycle 1: Install-ArcAgentInternal,
Backup-ArcConfiguration and Restore-ArcConfiguration fail closed, so an unmocked run
does not report success. Use New-ArcDeployment to build the onboarding command for review.

.PARAMETER ServerName
Target server for deployment.

.PARAMETER ConfigurationParams
Deployment configuration values used by the installation workflow.

.PARAMETER WorkspaceId
Workspace identifier used when deploying AMA.

.PARAMETER WorkspaceKey
Workspace key used when deploying AMA.

.PARAMETER DeployAMA
Includes Azure Monitor Agent deployment and related configuration.

.PARAMETER Force
Forces deployment behavior where supported by downstream helpers.

.OUTPUTS
PSCustomObject

.EXAMPLE
Deploy-ArcAgent -ServerName 'SERVER01' -ConfigurationParams $config -DeployAMA -WorkspaceId '<workspace-id>' -WorkspaceKey '<workspace-key>'
#>

if (-not (Get-Command -Name Install-AMAExtension -ErrorAction SilentlyContinue)) {
    function Install-AMAExtension {
        param([string]$ServerName, [string]$WorkspaceId, [string]$WorkspaceKey)
        return @{ Success = $true }
    }
}

if (-not (Get-Command -Name Set-DataCollectionRules -ErrorAction SilentlyContinue)) {
    function Set-DataCollectionRules {
        [CmdletBinding(SupportsShouldProcess)]
        param([string]$ServerName, [string]$WorkspaceId, [string]$RuleType)

        if (-not $PSCmdlet.ShouldProcess($ServerName, "Apply data collection rule configuration")) {
            return @{ Status = "Skipped" }
        }

        return @{ Status = "Success" }
    }
}

function Deploy-ArcAgent {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [hashtable]$ConfigurationParams,
        [Parameter()]
        [string]$WorkspaceId,
        [Parameter()]
        [string]$WorkspaceKey,
        [Parameter()]
        [switch]$DeployAMA,
        [Parameter()]
        [switch]$Force
    )

    begin {
        # Ensure a log path exists so Write-Log calls used by this function do not throw during tests or minimal setups.
        if (-not (Get-Variable -Name 'AzureArcFramework_LogPath' -Scope Global -ErrorAction SilentlyContinue) -or [string]::IsNullOrWhiteSpace($global:AzureArcFramework_LogPath)) {
            $global:AzureArcFramework_LogPath = Join-Path $env:TEMP 'AzureArcFramework.log'
        }

        $deploymentState = @{
            ServerName = $ServerName
            StartTime = Get-Date
            Status = "Starting"
            Steps = @()
            AMADeployed = $false
        }
    }

    process {
        # Respect caller-provided ErrorAction when deciding whether to rethrow validation failures.
        $callErrorAction = $null
        if ($PSBoundParameters.ContainsKey('ErrorAction')) {
            $callErrorAction = $PSBoundParameters['ErrorAction']
        }

        # Track whether the current failure should bubble up to the caller even without ErrorAction Stop.
        $rethrowOnFailure = $false

        $workspaceIdToUse = $WorkspaceId
        if (-not $workspaceIdToUse -and $ConfigurationParams -and $ConfigurationParams.ContainsKey('WorkspaceId')) {
            $workspaceIdToUse = $ConfigurationParams['WorkspaceId']
        }

        $workspaceKeyToUse = $WorkspaceKey
        if (-not $workspaceKeyToUse -and $ConfigurationParams -and $ConfigurationParams.ContainsKey('WorkspaceKey')) {
            $workspaceKeyToUse = $ConfigurationParams['WorkspaceKey']
        }

        Write-Log -Message "Starting deployment for server '$ServerName'" -Level "Information"
        # Early validation for AMA workspace parameters so we can fail fast before doing any work.
        if ($DeployAMA -and (-not $workspaceIdToUse -or -not $workspaceKeyToUse)) {
            Write-Log -Message "WorkspaceId and WorkspaceKey are required for AMA deployment" -Level "Error"
            $deploymentState.Status = "Failed"
            $deploymentState.Error = "WorkspaceId and WorkspaceKey are required for AMA deployment"

            if ($callErrorAction -eq 'SilentlyContinue' -or $callErrorAction -eq 'Continue' -or $callErrorAction -eq 'Ignore') {
                return [PSCustomObject]$deploymentState
            }

            throw "WorkspaceId and WorkspaceKey are required for AMA deployment"
        }

        # Assigned only by the backup step; the module runs under StrictMode, so the
        # failure path must find it defined even when it fails earlier (AR-07).
        $backup = $null

        try {
            # Prerequisite Check
            try {
                $prereqCheck = Test-ArcPrerequisites -ServerName $ServerName -WorkspaceId $workspaceIdToUse
            }
            catch {
                Write-Log -Message "Prerequisite validation failed: $($_.Exception.Message)" -Level "Error"
                $deploymentState.Status = "Failed"
                $deploymentState.Error = $_.Exception.Message
                $rethrowOnFailure = $true

                if ($callErrorAction -eq 'SilentlyContinue' -or $callErrorAction -eq 'Continue' -or $callErrorAction -eq 'Ignore') {
                    return [PSCustomObject]$deploymentState
                }

                throw
            }

            if (-not $prereqCheck.Success) {
                $deploymentState.Status = "Failed"
                $deploymentState.Error = $prereqCheck.Error
                Write-Log -Message "Prerequisites not met: $($prereqCheck.Error)" -Level "Error"
                $rethrowOnFailure = $true

                if ($callErrorAction -eq 'SilentlyContinue' -or $callErrorAction -eq 'Continue' -or $callErrorAction -eq 'Ignore') {
                    return [PSCustomObject]$deploymentState
                }

                throw "Prerequisites not met: $($prereqCheck.Error)"
            }
            $deploymentState.Steps += @{ Name = "Prerequisites"; Status = "Success" }

            # Backup existing configuration
            if ($PSCmdlet.ShouldProcess($ServerName, "Backup Configuration")) {
                $backup = Backup-ArcConfiguration -ServerName $ServerName
                $deploymentState.Steps += @{ Name = "Backup"; Status = "Success" }
            }

            # Deploy Arc Agent
            if ($PSCmdlet.ShouldProcess($ServerName, "Install Azure Arc agent")) {
                $arcDeployment = Install-ArcAgentInternal -ServerName $ServerName -Config $ConfigurationParams
                if (-not $arcDeployment.Success) {
                    throw "Arc deployment failed: $($arcDeployment.Error)"
                }
                $deploymentState.Steps += @{ Name = "ArcInstallation"; Status = "Success" }
            }

            # Deploy AMA if requested
            if ($DeployAMA) {
                $amaParams = @{
                    ServerName = $ServerName
                    WorkspaceId = $workspaceIdToUse
                    WorkspaceKey = $workspaceKeyToUse
                }

                $amaDeployment = Install-AMAExtension @amaParams
                if (-not $amaDeployment.Success) {
                    throw "AMA deployment failed: $($amaDeployment.Error)"
                }
                $deploymentState.Steps += @{ Name = "AMAInstallation"; Status = "Success" }
                $deploymentState.AMADeployed = $true

                # Configure Data Collection Rules
                $dcrParams = @{
                    ServerName = $ServerName
                    WorkspaceId = $workspaceIdToUse
                    RuleType = 'Security'
                }
                $dcrSetup = Set-DataCollectionRules @dcrParams
                $deploymentState.Steps += @{
                    Name = "DCRConfiguration"
                    Status = $dcrSetup.Status
                    Details = $dcrSetup.Changes
                }
            }

            # Validate Deployment
            $validation = Test-DeploymentHealth -ServerName $ServerName -ValidateAMA:$DeployAMA
            if (-not $validation.Success) {
                throw "Deployment validation failed: $($validation.Error)"
            }
            $deploymentState.Steps += @{ Name = "Validation"; Status = "Success" }

            $deploymentState.Status = "Success"
            $deploymentState.EndTime = Get-Date
        }
        catch {
            $deploymentState.Status = "Failed"
            $deploymentState.Error = $_.Exception.Message

            # Attempt rollback only to a backup that has a path (Restore-ArcConfiguration takes a hashtable)
            if ($backup -is [hashtable] -and $backup['Path']) {
                Write-Warning "Deployment failed. Attempting rollback..."
                $rollback = Restore-ArcConfiguration -ServerName $ServerName -Backup $backup
                $deploymentState.Rollback = $rollback
            }
            elseif ($null -ne $backup) {
                Write-Warning "Deployment failed. The backup has no restorable Path; rollback skipped."
            }

            Write-Log -Message "Deployment failed: $($deploymentState.Error)" -Level "Error"

            $shouldRethrow = $rethrowOnFailure
            if ($PSBoundParameters.ContainsKey('ErrorAction')) {
                $ea = $PSBoundParameters['ErrorAction']
                if ($ea -eq 'Stop') {
                    $shouldRethrow = $true
                }
            }

            if ($shouldRethrow) {
                Write-Error $_
                throw
            }
        }
    }

    end {
        return [PSCustomObject]$deploymentState
    }
}
<#
.SYNOPSIS
Builds the Azure Arc onboarding command for a target server.

.DESCRIPTION
Prepares deployment metadata, optionally validates service-principal onboarding
inputs, and returns the azcmagent connect command string that operators execute on
the target machine. The cmdlet does not perform the onboarding connection itself.

.PARAMETER ServerName
Server name used for tracking and deployment output.

.PARAMETER ResourceGroupName
Target resource group for the Arc server resource.

.PARAMETER SubscriptionId
Target Azure subscription identifier.

.PARAMETER Location
Azure location for the Arc server resource.

.PARAMETER TenantId
Target Microsoft Entra tenant identifier.

.PARAMETER CorrelationId
Optional correlation identifier appended to the onboarding command.

.PARAMETER ProxyUrl
Optional proxy URL passed to azcmagent.

.PARAMETER ServicePrincipalAppId
Optional service principal application identifier for non-interactive onboarding.

.PARAMETER ServicePrincipalSecret
Secure string secret paired with ServicePrincipalAppId. It is only checked for
presence: the secret is never converted to plain text or written to output. The
returned command carries the placeholder <SERVICE_PRINCIPAL_SECRET> in its place,
which the operator replaces with the secret on the target server when running
the command.

.OUTPUTS
PSCustomObject

.EXAMPLE
New-ArcDeployment -ServerName 'SERVER01' -ResourceGroupName 'arc-rg' -SubscriptionId '<subscription-id>' -Location 'eastus' -TenantId '<tenant-id>'

.NOTES
The returned onboarding command is operational evidence and should be preserved
with the deployment record. For service principal onboarding it holds the
<SERVICE_PRINCIPAL_SECRET> placeholder, never the secret, so the preserved command
does not contain the credential.

The returned command is PowerShell syntax: run it in a PowerShell session on the
target server. Each value passed to New-ArcDeployment that appears in the command is
a single-quoted PowerShell literal, so pasting the command does not run a $(...)
subexpression or a ;-separated command held in such a value. The secret placeholder
stays double-quoted, so a $, a backtick or a double quote in the secret pasted over
it must be escaped with a backtick; even escaped, a double quote can be altered by
Windows PowerShell 5.1 when it passes the secret to a native program.

New-ArcDeployment refuses a value that appears in the command when it contains a
double quote, ends in a backslash, is empty or contains a NUL character: Windows
PowerShell 5.1 can split or alter such values when it passes them to a native
program, and a NUL character ends the native command line.

The tags are one argument: Key=Value pairs separated by commas (the azcmagent
connect reference documents --tags as a comma-delimited list). New-ArcDeployment
refuses a tag key or value that contains a comma or an equals sign. A tag key or
value that contains a space is emitted without quotes of its own inside the tags
literal.
#>
function New-ArcDeployment {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerName, # For logging and potentially for future use if script is run remotely

        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,

        [Parameter(Mandatory = $true)]
        [string]$SubscriptionId,

        [Parameter(Mandatory = $true)]
        [string]$Location, # Azure location for the Arc server resource

        [Parameter(Mandatory = $true)]
        [string]$TenantId,

        [Parameter()]
        [string]$CorrelationId, # For tracking, passed to azcmagent

        [Parameter()]
        [hashtable]$Tags = @{},

        [Parameter()]
        [string]$Cloud = "AzureCloud", # e.g., AzureCloud, AzureUSGovernment

        [Parameter()]
        [string]$ProxyUrl,

        [Parameter()]
        [string]$ProxyBypass, # Comma-separated list of hosts/CIDRs

        [Parameter()]
        [string]$ServicePrincipalAppId, # For service principal onboarding

        [Parameter()]
        [securestring]$ServicePrincipalSecret, # For service principal onboarding

        [Parameter()] # Path to a script that installs the azcmagent
        [string]$AgentInstallationScriptPath,

        [Parameter()] # Arguments for the agent installation script
        [string]$AgentInstallationArguments,

        [Parameter(Mandatory = $false)] # Specify the path to the azcmagent executable
        [string]$AzcmagentPath = "azcmagent" # Default to being in PATH

    )

    begin {
        # Windows PowerShell 5.1 cannot use Ignore as a preference: Write-Error would throw NotSupportedException.
        if ("$ErrorActionPreference" -eq 'Ignore') { $ErrorActionPreference = 'SilentlyContinue' }

        Write-Verbose "Starting New Arc Deployment process for server '$ServerName'."

        if (-not (Get-Module -Name Az.Accounts -ListAvailable)) {
            Write-Error "Az.Accounts module is required for some operations (like SP validation, not implemented here yet)."
            # For now, this is a soft check as direct azcmagent doesn't need it from this script's perspective
        }

        # Validate that if SP AppId is provided, Secret is also provided.
        # Treat empty/whitespace AppId as not provided.
        $hasServicePrincipalAppId = -not [string]::IsNullOrWhiteSpace($ServicePrincipalAppId)
        $hasServicePrincipalSecret = ($null -ne $ServicePrincipalSecret)

        if ($hasServicePrincipalAppId -xor $hasServicePrincipalSecret) {
            throw "Both ServicePrincipalAppId and ServicePrincipalSecret must be provided for service principal onboarding."
        }
    }

    process {
        # A caller that silences errors goes on after the throw in begin. Not ThrowTerminatingError: its record holds
        # the line of the caller, where a secret can stand.
        if ($hasServicePrincipalAppId -xor $hasServicePrincipalSecret) { return }

        Write-Verbose "Initiating Azure Arc onboarding for server: $ServerName"
        Write-Verbose "Target Resource Group: $ResourceGroupName, Subscription: $SubscriptionId, Location: $Location, Tenant: $TenantId"

        # Placeholder for Agent Installation
        if ($AgentInstallationScriptPath) {
            if (Test-Path $AgentInstallationScriptPath) {
                Write-Verbose "Attempting to execute agent installation script: $AgentInstallationScriptPath"
                if ($PSCmdlet.ShouldProcess("Execute Agent Installation Script '$AgentInstallationScriptPath'", "Execute")) {
                    try {
                        # This is a placeholder for executing the script.
                        # In a real scenario, consider Start-Process or Invoke-Command for more control.
                        # & $AgentInstallationScriptPath $AgentInstallationArguments
                        Write-Warning "Agent installation script execution is a placeholder. Please ensure agent is installed."
                    } catch {
                        Write-Error "Error during agent installation script execution: $($_.Exception.Message)"
                        throw "Agent installation failed."
                    }
                } else {
                     Write-Warning "Agent installation skipped due to -WhatIf or user declining confirmation."
                }
            } else {
                Write-Warning "Agent installation script not found at '$AgentInstallationScriptPath'. Skipping installation."
            }
        } else {
            Write-Information "No agent installation script provided. Assuming agent is already installed or will be installed manually."
        }

        # Every operator value that appears in the command becomes a single-quoted
        # PowerShell literal. CodeGeneration escapes ' and the typographic quotes
        # U+2018-U+201B, which PowerShell also reads as single quotes. A value that
        # Windows PowerShell 5.1 can split or alter when passing it to a native program
        # (a double quote, a trailing backslash, an empty value), or that a NUL would cut
        # short, is refused before any command text is written. With -TagText, a comma or
        # an equals sign is refused too: in the tags argument a comma separates the pairs and
        # an equals sign separates a key from its value.
        function Assert-OnboardingValue(
            [string]$Name,
            [string]$Value,
            [string]$Why = 'PowerShell can split, alter or cut it short when passing it to a native program',
            [switch]$TagText) {
            $reason = $null
            if ([string]::IsNullOrEmpty($Value)) { $reason = 'is empty' }
            if ($TagText -and $Value.Contains(',')) { $reason = 'contains a comma' }
            if ($TagText -and $Value.Contains('=')) { $reason = 'contains an equals sign' }
            if ($Value.Contains('"')) { $reason = 'contains a double quote' }
            if ($Value.EndsWith('\', [StringComparison]::Ordinal)) { $reason = 'ends in a backslash' }
            if ($Value.IndexOf([char]0) -ge 0) { $reason = 'contains a NUL character' }
            if ($reason) {
                $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new(
                        [System.ArgumentException]::new("$Name $reason. New-ArcDeployment refuses such a value because $Why."),
                        'OnboardingValueRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $Name))
            }
        }
        function ConvertTo-OnboardingLiteral([string]$Name, [string]$Value) {
            Assert-OnboardingValue -Name $Name -Value $Value
            "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value) + "'"
        }

        # Construct azcmagent connect command; the call operator runs the quoted path.
        $connectCommand = '& ' + (ConvertTo-OnboardingLiteral -Name 'AzcmagentPath' -Value $AzcmagentPath) + ' connect'
        $connectCommand += ' --resource-group ' + (ConvertTo-OnboardingLiteral -Name 'ResourceGroupName' -Value $ResourceGroupName)
        $connectCommand += ' --subscription-id ' + (ConvertTo-OnboardingLiteral -Name 'SubscriptionId' -Value $SubscriptionId)
        $connectCommand += ' --location ' + (ConvertTo-OnboardingLiteral -Name 'Location' -Value $Location)
        $connectCommand += ' --tenant-id ' + (ConvertTo-OnboardingLiteral -Name 'TenantId' -Value $TenantId)

        if ($hasServicePrincipalAppId) {
            # The secret stays a SecureString and is never converted to plain text. The
            # command carries an inert placeholder that the operator replaces with the
            # secret on the target server when running the command.
            $connectCommand += ' --service-principal-id ' + (ConvertTo-OnboardingLiteral -Name 'ServicePrincipalAppId' -Value $ServicePrincipalAppId)
            $connectCommand += ' --service-principal-secret "<SERVICE_PRINCIPAL_SECRET>"'
        }

        if ($CorrelationId) {
            $connectCommand += ' --correlation-id ' + (ConvertTo-OnboardingLiteral -Name 'CorrelationId' -Value $CorrelationId)
        }

        if ($Cloud -ne "AzureCloud") {
            $connectCommand += ' --cloud ' + (ConvertTo-OnboardingLiteral -Name 'Cloud' -Value $Cloud)
        }

        if ($ProxyUrl) {
            $connectCommand += ' --proxy-url ' + (ConvertTo-OnboardingLiteral -Name 'ProxyUrl' -Value $ProxyUrl)
            if ($ProxyBypass) {
                $connectCommand += ' --proxy-bypass ' + (ConvertTo-OnboardingLiteral -Name 'ProxyBypass' -Value $ProxyBypass)
            }
        }

        if ($Tags.Count -gt 0) {
            # The tags argument is one list of Key=Value pairs separated by commas. Each key
            # and each value is checked on its own, and the joined string again when it is quoted.
            $tagWhy = 'a tag key or value must pass the same checks wherever it sits in the comma-separated Key=Value list of the tags argument'
            $tagPairs = foreach ($key in $Tags.Keys) {
                Assert-OnboardingValue -Name 'Tags key' -Value ([string]$key) -Why $tagWhy -TagText
                Assert-OnboardingValue -Name 'Tags value' -Value ([string]$Tags[$key]) -Why $tagWhy -TagText
                "$key=$($Tags[$key])"
            }
            $connectCommand += ' --tags ' + (ConvertTo-OnboardingLiteral -Name 'Tags' -Value (@($tagPairs) -join ','))
        }

        Write-Information "Generated azcmagent connect command (PowerShell syntax; run it in a PowerShell session):"
        Write-Information $connectCommand

        if ($PSCmdlet.ShouldProcess("Execute the azcmagent connect command on server '$ServerName' (locally)", "Execute Onboarding Command")) {
            Write-Information "Please execute the above command on the server '$ServerName' to complete Arc onboarding." -InformationAction Continue
            Write-Warning "This script will not execute the command directly in this version. Manual execution is required."
            # In a future version, this could use Invoke-Command for remote execution or Start-Process for local.
            # For example (local execution):
            # try {
            #     Invoke-Expression -Command $connectCommand -ErrorAction Stop
            #     Write-Information "azcmagent connect command executed. Check agent status with '$AzcmagentPath show'." -InformationAction Continue
            # } catch {
            #     Write-Error "Error executing azcmagent connect: $($_.Exception.Message)"
            #     throw "azcmagent connect command failed."
            # }
        } else {
            Write-Warning "azcmagent connect command execution skipped due to -WhatIf or user declining confirmation."
        }

        $output = [PSCustomObject]@{
            ServerName          = $ServerName
            ResourceGroupName   = $ResourceGroupName
            SubscriptionId      = $SubscriptionId
            Location            = $Location
            TenantId            = $TenantId
            OnboardingCommand   = $connectCommand
            Status              = "CommandGenerated"
            Timestamp           = Get-Date
        }
        return $output
    }

    end {
        Write-Verbose "Finished New Arc Deployment process for server '$ServerName'."
    }
}

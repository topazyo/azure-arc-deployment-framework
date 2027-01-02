<#
.SYNOPSIS
Retrieves Azure Connected Machine Agent configuration and supporting metadata.

.DESCRIPTION
Collects Arc agent configuration files, service state, parsed key fields, and
optional extension, log, registry, environment, and network details for a
target server. Sensitive values remain redacted unless explicitly requested.

.PARAMETER ServerName
Target server to inspect.

.PARAMETER DetailLevel
Controls whether the result includes basic, detailed, or full supporting data.

.PARAMETER IncludeSecrets
Returns the raw configuration file text in ConfigFiles and parsed values
without redaction. Without it, ConfigFiles holds only each file's path and
text length, and parsed values whose names look secret-bearing, URLs and proxy
values are redacted (ConvertTo-RedactedArcConfig).
The proxy values in NetworkConfig (DetailLevel Full) are redacted either way.
No in-module caller passes it; never log its output.

.PARAMETER AsObject
Returns the parsed agent configuration object instead of the full wrapper.

.OUTPUTS
PSCustomObject
#>
function Get-ArcAgentConfig {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [ValidateSet('Basic', 'Detailed', 'Full')]
        [string]$DetailLevel = 'Basic',
        [Parameter()]
        [switch]$IncludeSecrets,
        [Parameter()]
        [switch]$AsObject
    )

    begin {
        $configResult = @{
            ServerName = $ServerName
            Timestamp = Get-Date
            ConfigFound = $false
            ConfigFiles = @{}
            ParsedConfig = @{}
            ServiceConfig = @{}
            Error = $null
        }

        # Define config file paths
        $configPaths = @{
            AgentConfig = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\agentconfig.json"
            GuestConfig = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\gc_agent_config.json"
            ExtensionConfig = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\extensionconfig.json"
            IdentityConfig = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\identityconfig.json"
            StateConfig = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\state"
        }

        Write-Verbose "Retrieving Arc agent configuration from $ServerName"
    }

    process {
        try {
            # Check if server is reachable
            if (-not (Test-Connection -ComputerName $ServerName -Count 1 -Quiet)) {
                throw "Server $ServerName is not reachable"
            }

            # Check if Arc agent is installed
            $agentPath = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent"
            if (-not (Test-Path $agentPath)) {
                throw "Azure Connected Machine Agent is not installed on $ServerName"
            }

            # Get service configuration from the target (AR-59). $null means the service is
            # absent; a query that failed is recorded as an Error, never as an absent service,
            # and does not stop the file reads below, which use the admin share, not WinRM.
            $serviceConfig = @{}
            foreach ($serviceEntry in @(@{ Key = 'HIMDSService'; Name = 'himds' }, @{ Key = 'GCADService'; Name = 'gcad' })) {
                try {
                    $service = Get-RemoteServiceStatus -ServerName $ServerName -Name $serviceEntry.Name
                    $serviceConfig[$serviceEntry.Key] = if ($null -ne $service) {
                        @{
                            Status = $service.Status
                            StartType = $service.StartType
                            DisplayName = $service.DisplayName
                        }
                    } else { $null }
                }
                catch {
                    $serviceConfig[$serviceEntry.Key] = @{ Error = "Service query failed: $($_.Exception.Message)" }
                }
            }
            $configResult.ServiceConfig = $serviceConfig

            # Read configuration files. The raw text stays in this local table: the
            # returned ConfigFiles carries it only with -IncludeSecrets, because callers
            # embed the whole result in diagnostics exports (AR-56).
            $rawConfigContent = @{}
            foreach ($configFile in $configPaths.GetEnumerator()) {
                if (Test-Path $configFile.Value) {
                    try {
                        $content = Get-Content -Path $configFile.Value -Encoding UTF8 -Raw -ErrorAction Stop
                        # Windows PowerShell 5.1 adds the file's provider properties to the text, and JSON shows them.
                        if ($null -ne $content) { $content = "$content" }
                        $rawConfigContent[$configFile.Key] = $content
                        if ($IncludeSecrets) {
                            $configResult.ConfigFiles[$configFile.Key] = $content
                        }
                        else {
                            # No content hash: an unkeyed hash of secret-bearing text would let a
                            # reader of the diagnostics export test a guessed secret (PR-111).
                            $configResult.ConfigFiles[$configFile.Key] = @{
                                Path = $configFile.Value
                                Length = ([string]$content).Length
                            }
                        }
                        $configResult.ConfigFound = $true
                    }
                    catch {
                        $configResult.ConfigFiles[$configFile.Key] = "Error reading file: $_"
                    }
                }
                else {
                    $configResult.ConfigFiles[$configFile.Key] = "File not found"
                }
            }

            # Parse the files that were read
            foreach ($configFile in $rawConfigContent.GetEnumerator()) {
                try {
                    $parsedConfig = $configFile.Value | ConvertFrom-Json -ErrorAction Stop

                    # Remove secrets from every file, at any depth, if not requested
                    if (-not $IncludeSecrets) {
                        $parsedConfig = ConvertTo-RedactedArcConfig -InputObject $parsedConfig
                    }

                    $configResult.ParsedConfig[$configFile.Key] = $parsedConfig
                }
                catch {
                    # The parser's message can quote the malformed text (Windows PowerShell 5.1:
                    # "Invalid JSON primitive: <token>"; PowerShell 7: the property path), so
                    # the default output keeps only the exception type.
                    $configResult.ParsedConfig[$configFile.Key] = if ($IncludeSecrets) {
                        "Error parsing JSON: $_"
                    }
                    else {
                        "Error parsing JSON ($($_.Exception.GetType().Name))"
                    }
                }
            }

            # Get additional details based on detail level
            if ($DetailLevel -in 'Detailed', 'Full') {
                # Get installed extensions
                $extensionsPath = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\Extensions"
                if (Test-Path $extensionsPath) {
                    $extensions = Get-ChildItem -Path $extensionsPath -Directory | ForEach-Object {
                        $extensionConfig = Join-Path $_.FullName "config\*.settings"
                        $configFiles = Get-ChildItem -Path $extensionConfig -ErrorAction SilentlyContinue

                        @{
                            Name = $_.Name
                            Path = $_.FullName
                            ConfigFiles = $configFiles | ForEach-Object { $_.Name }
                            Status = if (Test-Path (Join-Path $_.FullName "status")) { "Installed" } else { "Unknown" }
                        }
                    }
                    $configResult.Extensions = $extensions
                }

                # Get logs summary
                $logsPath = "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\logs"
                if (Test-Path $logsPath) {
                    $logs = Get-ChildItem -Path $logsPath -File | ForEach-Object {
                        @{
                            Name = $_.Name
                            Size = $_.Length
                            LastWriteTime = $_.LastWriteTime
                        }
                    }
                    $configResult.Logs = $logs
                }
            }

            # Get full system details for 'Full' detail level
            if ($DetailLevel -eq 'Full') {
                # Get registry configuration
                $registryConfig = Invoke-Command -ComputerName $ServerName -ScriptBlock {
                    $arcRegPath = "HKLM:\SOFTWARE\Microsoft\Azure Connected Machine Agent"
                    if (Test-Path $arcRegPath) {
                        Get-ItemProperty -Path $arcRegPath
                    }
                }
                $configResult.RegistryConfig = $registryConfig

                # Get environment variables
                $envVars = Invoke-Command -ComputerName $ServerName -ScriptBlock {
                    Get-ChildItem Env: | Where-Object { $_.Name -like "*AZURE*" -or $_.Name -like "*ARC*" }
                }
                $configResult.EnvironmentVariables = $envVars

                # Get network configuration
                $networkConfig = Get-NetworkConfiguration -ServerName $ServerName
                $configResult.NetworkConfig = $networkConfig
            }

            # Extract key information for easier access
            if ($configResult.ParsedConfig.ContainsKey('AgentConfig')) {
                $agentConfig = $configResult.ParsedConfig.AgentConfig
                $configResult.KeyInfo = @{
                    ResourceId = $agentConfig.resourceId
                    TenantId = $agentConfig.tenantId
                    Location = $agentConfig.location
                    SubscriptionId = if ($agentConfig.resourceId) {
                        $agentConfig.resourceId.Split('/')[2]
                    } else { $null }
                    ResourceGroup = if ($agentConfig.resourceId) {
                        $agentConfig.resourceId.Split('/')[4]
                    } else { $null }
                    MachineName = $agentConfig.machineName
                    Tags = $agentConfig.tags
                    LastHeartbeat = if (Test-Path "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\state\heartbeat") {
                        (Get-Item "\\$ServerName\c$\Program Files\Azure Connected Machine Agent\config\state\heartbeat" -ErrorAction SilentlyContinue).LastWriteTime
                    } else { $null }
                }
            }
        }
        catch {
            $configResult.Error = $_.Exception.Message
            Write-Verbose "Failed to retrieve Arc agent configuration: $($_.Exception.Message)"
        }
    }

    end {
        # Return as PSObject if requested
        if ($AsObject -and $configResult.ConfigFound) {
            return [PSCustomObject]$configResult.ParsedConfig.AgentConfig
        }

        return [PSCustomObject]$configResult
    }
}

<#
.SYNOPSIS
Tells whether a configuration name contains a secret word.

.DESCRIPTION
Ignores case in the same way in every culture: in a Turkish session -match does not
find 'credential' in 'CREDENTIAL'. The Turkish letters U+0130 and U+0131 count as i,
and the Kelvin sign U+212A as k. Start-AIRemediationWorkflow has a copy of this test,
because that file also runs without the module.

.PARAMETER Name
Name of a property or a dictionary key.
#>
function Test-SecretConfigName {
    [CmdletBinding()]
    param ([string]$Name)

    # No bare 'pass': it would match proxy 'bypass' lists.
    $secretNamePattern = 'key|secret|password|passphrase|pwd|credential|creds|token|bearer|authorization|assertion|connectionstring|certificate|signature|protectedsettings|sasuri|sasurl'
    $plainName = $Name -creplace '[\u0130\u0131]', 'i' -creplace '\u212A', 'k'
    [regex]::IsMatch($plainName, $secretNamePattern, 'IgnoreCase, CultureInvariant')
}

<#
.SYNOPSIS
Redacts secret-bearing values in a parsed agent configuration object.

.DESCRIPTION
Walks the objects, dictionaries and arrays that ConvertFrom-Json returns, at any
depth. A property or entry whose name contains a secret word (Test-SecretConfigName)
has its whole value, including any subtree, replaced with '*** REDACTED ***'. A
dictionary that cannot be changed is replaced whole. In a string that holds '://', and
in any string under a name that contains 'proxy', the text between the scheme, if
there is one, and the last '@' is replaced (Get-ProxyCredentialPattern). Any other secret stored under a name the
test does not find is not redacted.

.PARAMETER InputObject
Parsed configuration (ConvertFrom-Json output). Objects and dictionaries are changed in place.

.PARAMETER UnderProxyName
The value is under a name that contains 'proxy'. Set by the recursion.
#>
function ConvertTo-RedactedArcConfig {
    [CmdletBinding()]
    param (
        [Parameter()]
        [AllowNull()]
        $InputObject,
        [Parameter()]
        [switch]$UnderProxyName
    )

    if ($null -eq $InputObject -or $InputObject -is [System.ValueType]) {
        return $InputObject
    }

    if ($InputObject -is [string]) {
        if ($UnderProxyName -or $InputObject.Contains('://')) {
            return $InputObject -replace (Get-ProxyCredentialPattern), '$1<redacted>@'
        }
        return $InputObject
    }

    # Before the IEnumerable branch: foreach yields a dictionary itself, not its entries.
    if ($InputObject -is [System.Collections.IDictionary]) {
        try {
            # PSBase, because Keys can be an entry. A copy of the keys, because the loop changes the dictionary.
            # [object], because an ordered dictionary takes a number for a position.
            foreach ($key in @($InputObject.PSBase.Keys)) {
                if (Test-SecretConfigName -Name $key) {
                    $InputObject[$key] = '*** REDACTED ***'
                }
                else {
                    $InputObject[[object]$key] = ConvertTo-RedactedArcConfig -InputObject $InputObject[[object]$key] -UnderProxyName:($UnderProxyName -or $key -match 'proxy')
                }
            }
        }
        catch {
            # A read-only dictionary, for example. Its secrets must not be returned.
            return '*** REDACTED ***'
        }
        return $InputObject
    }

    if ($InputObject -is [System.Collections.IEnumerable]) {
        # The leading comma keeps a one-element or empty array an array.
        return , @(foreach ($item in $InputObject) { ConvertTo-RedactedArcConfig -InputObject $item -UnderProxyName:$UnderProxyName })
    }

    foreach ($property in @($InputObject.PSObject.Properties)) {
        if (Test-SecretConfigName -Name $property.Name) {
            $property.Value = '*** REDACTED ***'
        }
        else {
            $property.Value = ConvertTo-RedactedArcConfig -InputObject $property.Value -UnderProxyName:($UnderProxyName -or $property.Name -match 'proxy')
        }
    }
    return $InputObject
}

<#
.SYNOPSIS
Returns the pattern that finds the user name and password in one proxy URL.

.DESCRIPTION
Replace a match with '$1<redacted>@'. It covers everything between the scheme, which
is optional, and the last '@', because a password can hold any character. The scheme,
host and port stay readable. Not for a list of proxies: it would hide only the text
before the last '@' and leave the entries after it.
#>
function Get-ProxyCredentialPattern {
    # (?>...) does not try shorter runs of leading spaces: that would be slow on a long run.
    '(?s)^((?>\s*)(?:[A-Za-z][A-Za-z0-9+.-]*://)?).*@'
}

<#
.SYNOPSIS
Reads a server's proxy settings and redacts the proxy values on the target.

.DESCRIPTION
Returns WinHTTP (the netsh lines), WinINet (ProxyServer, ProxyOverride, ProxyEnable
and AutoConfigURL, each only when the registry has it) and Environment (HTTP_PROXY).
The redaction runs on the target, before the values are returned.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-RemoteProxySetting {
    [CmdletBinding()]
    param ([string]$ServerName)

    Invoke-Command -ComputerName $ServerName -ArgumentList (Get-ProxyCredentialPattern) -ScriptBlock {
        param ([string]$UserInfoPattern)

        $registry = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
        $settings = @{}
        foreach ($name in 'ProxyServer', 'ProxyOverride', 'ProxyEnable', 'AutoConfigURL') {
            $property = $registry.PSObject.Properties[$name]
            if ($property) { $settings[$name] = $property.Value }
        }
        # ProxyServer and a netsh line can list several proxies. A ';' or a space can stand in a
        # password or between two entries, so an '@' anywhere hides the whole value.
        if ("$($settings['ProxyServer'])".Contains('@')) { $settings['ProxyServer'] = '<redacted>' }
        if ($settings['AutoConfigURL']) {
            $settings['AutoConfigURL'] = $settings['AutoConfigURL'] -replace $UserInfoPattern, '$1<redacted>@'
        }

        $environment = [System.Environment]::GetEnvironmentVariable('HTTP_PROXY')
        if ($environment) { $environment = $environment -replace $UserInfoPattern, '$1<redacted>@' }

        @{
            # No pipeline: module logging can write its input to the target's event log.
            WinHTTP = foreach ($line in netsh winhttp show proxy) {
                if ("$line".Contains('@')) { '<redacted>' } else { $line }
            }
            WinINet = if ($registry) { [pscustomobject]$settings } else { $null }
            Environment = $environment
        }
    }
}

<#
.SYNOPSIS
Collects network, proxy, and firewall context for Arc agent troubleshooting.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-NetworkConfiguration {
    [CmdletBinding()]
    param ([string]$ServerName)

    try {
        $proxySettings = Get-RemoteProxySetting -ServerName $ServerName
        $networkConfig = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            $azureManagementEndpoint = 'management.azure.com'
            $azureIdentityEndpoint = 'login.microsoftonline.com'
            @{
                IPConfiguration = Get-NetIPConfiguration | Select-Object InterfaceAlias, IPv4Address, IPv4DefaultGateway, DNSServer
                Connectivity = @{
                    AzureManagement = Test-NetConnection -ComputerName $azureManagementEndpoint -Port 443 -WarningAction SilentlyContinue
                    AzureIdentity = Test-NetConnection -ComputerName $azureIdentityEndpoint -Port 443 -WarningAction SilentlyContinue
                }
                FirewallRules = Get-NetFirewallRule | Where-Object {
                    $_.DisplayName -like "*Azure*" -or
                    $_.DisplayName -like "*Arc*"
                } | Select-Object DisplayName, Enabled, Direction, Action
            }
        }

        $networkConfig['ProxySettings'] = $proxySettings
        return $networkConfig
    }
    catch {
        Write-Verbose "Failed to get network configuration: $($_.Exception.Message)"
        return $null
    }
}
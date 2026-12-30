<#
.SYNOPSIS
Collects consolidated system state for troubleshooting and validation flows.

.DESCRIPTION
Builds a structured snapshot of operating system, hardware, network, security and
agent state for a target server. -IncludeAMA adds the Azure Monitor Agent service.

.PARAMETER ServerName
Target server to inspect.

.PARAMETER IncludeAMA
Includes the state of the Azure Monitor Agent service.

.PARAMETER DetailedScan
Adds nothing yet: the function warns and returns the same snapshot.

.OUTPUTS
PSCustomObject
#>
function Get-SystemState {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [switch]$IncludeAMA,
        [Parameter()]
        [switch]$DetailedScan
    )

    begin {
        $systemState = @{
            ServerName = $ServerName
            Timestamp = Get-Date
            OS = @{}
            Hardware = @{}
            Network = @{}
            Security = @{}
            Agents = @{
                Arc = @{}
                AMA = @{}
            }
        }

        if ($DetailedScan) {
            Write-Warning 'Get-SystemState has no detailed data to collect yet; -DetailedScan adds nothing.'
        }
    }

    process {
        try {
            # OS Information
            $os = Get-WmiObject Win32_OperatingSystem -ComputerName $ServerName
            $systemState.OS = @{
                Version = $os.Version
                BuildNumber = $os.BuildNumber
                ServicePack = $os.ServicePackMajorVersion
                LastBoot = [Management.ManagementDateTimeConverter]::ToDateTime($os.LastBootUpTime)
                Architecture = $os.OSArchitecture
                InstallDate = [Management.ManagementDateTimeConverter]::ToDateTime($os.InstallDate)
            }

            # Hardware Resources
            $cpu = Get-WmiObject Win32_Processor -ComputerName $ServerName
            $memory = Get-WmiObject Win32_ComputerSystem -ComputerName $ServerName
            $disk = Get-WmiObject Win32_LogicalDisk -ComputerName $ServerName -Filter "DeviceID='C:'"

            $systemState.Hardware = @{
                CPU = @{
                    Name = $cpu.Name
                    NumberOfCores = $cpu.NumberOfCores
                    LoadPercentage = $cpu.LoadPercentage
                }
                Memory = @{
                    TotalGB = [math]::Round($memory.TotalPhysicalMemory / 1GB, 2)
                    FreeGB = [math]::Round(($os.FreePhysicalMemory / 1MB), 2)
                }
                Disk = @{
                    TotalGB = [math]::Round($disk.Size / 1GB, 2)
                    FreeGB = [math]::Round($disk.FreeSpace / 1GB, 2)
                    PercentFree = [math]::Round(($disk.FreeSpace / $disk.Size) * 100, 2)
                }
            }

            # Network Configuration
            $network = Get-WmiObject Win32_NetworkAdapterConfiguration -ComputerName $ServerName |
                Where-Object { $_.IPEnabled }
            $systemState.Network = @{
                Adapters = $network | ForEach-Object {
                    @{
                        Name = $_.Description
                        IPAddress = $_.IPAddress
                        SubnetMask = $_.IPSubnet
                        DefaultGateway = $_.DefaultIPGateway
                        DNSServers = $_.DNSServerSearchOrder
                    }
                }
                Proxy = Get-ProxyConfiguration -ServerName $ServerName
            }

            # Security Settings
            $systemState.Security = @{
                TLS = Get-TLSConfiguration -ServerName $ServerName
                Firewall = Get-FirewallStatus -ServerName $ServerName
                Certificates = Get-CertificateStatus -ServerName $ServerName
                WindowsUpdate = Get-WindowsUpdateStatus -ServerName $ServerName
            }

            # Arc Agent State
            $arcService = Get-RemoteServiceStatus -Name "himds" -ServerName $ServerName
            $systemState.Agents.Arc = @{
                Installed = $null -ne $arcService
                Status = if ($null -ne $arcService) { $arcService.Status } else { $null }
                StartType = if ($null -ne $arcService) { $arcService.StartType } else { $null }
                Configuration = Get-ArcAgentConfig -ServerName $ServerName
            }

            # AMA State (if requested)
            if ($IncludeAMA) {
                $amaService = Get-RemoteServiceStatus -Name "AzureMonitorAgent" -ServerName $ServerName
                $systemState.Agents.AMA = @{
                    Installed = $null -ne $amaService
                    Status = if ($null -ne $amaService) { $amaService.Status } else { $null }
                    StartType = if ($null -ne $amaService) { $amaService.StartType } else { $null }
                }
            }
        }
        catch {
            Write-Verbose "Failed to collect system state: $($_.Exception.Message)"
            $systemState.Error = @{
                Message = $_.Exception.Message
                Time = Get-Date
                Details = $_.Exception.StackTrace
            }
        }
    }

    end {
        return [PSCustomObject]$systemState
    }
}

<#
.SYNOPSIS
Reads SCHANNEL protocol settings from a target server.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-TLSConfiguration {
    param ([string]$ServerName)

    try {
        $result = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            $protocols = @()
            $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols"
            if (Test-Path $regPath) {
                Get-ChildItem $regPath | ForEach-Object {
                    $protocolName = $_.PSChildName
                    $enabled = Get-ItemProperty -Path "$($_.PSPath)\Client" -Name "Enabled" -ErrorAction SilentlyContinue
                    if ($enabled) {
                        $protocols += @{
                            Protocol = $protocolName
                            Enabled = $enabled.Enabled -eq 1
                        }
                    }
                }
            }
            return $protocols
        }
        return $result
    }
    catch {
        Write-Warning "Failed to get TLS configuration: $_"
        return $null
    }
}

<#
.SYNOPSIS
Retrieves firewall profile state and Azure Arc related firewall rules.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-FirewallStatus {
    param ([string]$ServerName)

    try {
        $firewallStatus = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            $fw = New-Object -ComObject HNetCfg.FwPolicy2
            @{
                DomainProfile = $fw.FirewallEnabled($fw.CurrentProfileTypes -band 1)
                PrivateProfile = $fw.FirewallEnabled($fw.CurrentProfileTypes -band 2)
                PublicProfile = $fw.FirewallEnabled($fw.CurrentProfileTypes -band 4)
                Rules = Get-NetFirewallRule | Where-Object {
                    $_.DisplayName -like "*Azure*" -or
                    $_.DisplayName -like "*Arc*" -or
                    $_.DisplayName -like "*Monitor*"
                } | Select-Object -Property DisplayName, Direction, Action, Enabled
            }
        }
        return $firewallStatus
    }
    catch {
        Write-Warning "Failed to get firewall status: $_"
        return $null
    }
}

<#
.SYNOPSIS
Summarizes Azure-related machine certificates on a target server.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-CertificateStatus {
    param ([string]$ServerName)

    try {
        $certStatus = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            Get-ChildItem Cert:\LocalMachine\My | Where-Object {
                $_.Subject -like "*Azure*" -or
                $_.Subject -like "*Arc*" -or
                $_.Subject -like "*Monitor*"
            } | ForEach-Object {
                @{
                    Subject = $_.Subject
                    Thumbprint = $_.Thumbprint
                    NotAfter = $_.NotAfter
                    NotBefore = $_.NotBefore
                    IsValid = $_.NotAfter -gt (Get-Date) -and $_.NotBefore -lt (Get-Date)
                }
            }
        }
        return $certStatus
    }
    catch {
        Write-Warning "Failed to get certificate status: $_"
        return $null
    }
}

<#
.SYNOPSIS
Collects Windows Update history and pending-update context.

.PARAMETER ServerName
Target server to inspect.
#>
function Get-WindowsUpdateStatus {
    param ([string]$ServerName)

    try {
        $updateStatus = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            $session = New-Object -ComObject Microsoft.Update.Session
            $searcher = $session.CreateUpdateSearcher()
            $pendingCount = $searcher.GetTotalHistoryCount()
            $history = $searcher.QueryHistory(0, $pendingCount)

            @{
                LastUpdateCheck = $(if ($searcher.GetTotalHistoryCount() -gt 0) { $history[0].Date } else { $null })
                InstalledHotfixes = @(Get-WmiObject -Class Win32_QuickFixEngineering).Count
                LastInstalledUpdate = $history | Where-Object { $_.Operation -eq 1 } |
                    Select-Object -First 1 | ForEach-Object { $_.Date }
            }
        }
        return $updateStatus
    }
    catch {
        Write-Warning "Failed to get Windows Update status: $_"
        return $null
    }
}
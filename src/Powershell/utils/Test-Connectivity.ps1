<#
.SYNOPSIS
Tests server reachability and required endpoint connectivity.

.DESCRIPTION
Checks whether the target server is reachable, tests connectivity to the configured
Arc and monitoring endpoints, optionally gathers detailed network data, and
returns an overall connectivity result. The result is Failed when a required endpoint
fails its TCP test or, on port 443, its TLS test. NotTested names a default endpoint that
was left out; it does not affect the result.

.PARAMETER ServerName
Target server to test.

.PARAMETER Endpoints
Optional endpoint map to use instead of the built-in defaults.

.PARAMETER WorkspaceId
Log Analytics workspace ID in GUID form, used when -Endpoints is not given. The Log
Analytics host name starts with this ID, so without it that endpoint is left out. An ID in
another form fails the endpoint and is not sent anywhere.

.PARAMETER TimeoutSeconds
Timeout value used by downstream connectivity checks.

.PARAMETER DetailedOutput
Includes IP configuration, proxy settings, firewall rules, and route data.

.OUTPUTS
PSCustomObject

.EXAMPLE
Test-Connectivity -ServerName 'SERVER01' -DetailedOutput
#>
function Test-Connectivity {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$ServerName,
        [Parameter()]
        [hashtable]$Endpoints,
        [Parameter()]
        [int]$TimeoutSeconds = 30,
        [Parameter()]
        [switch]$DetailedOutput,
        [Parameter()]
        [string]$WorkspaceId
    )

    begin {
        # Windows PowerShell 5.1 cannot use Ignore as a preference: Write-Error would throw NotSupportedException.
        if ("$ErrorActionPreference" -eq 'Ignore') { $ErrorActionPreference = 'SilentlyContinue' }

        $notTested = @()
        $workspaceError = $null
        if (-not $Endpoints) {
            $Endpoints = @{
                'Arc Management' = @{
                    Host = 'management.azure.com'
                    Port = 443
                    Required = $true
                }
                'Arc Authentication' = @{
                    Host = 'login.microsoftonline.com'
                    Port = 443
                    Required = $true
                }
                'Monitor Gateway' = @{
                    Host = 'global.handler.control.monitor.azure.com'
                    Port = 443
                    Required = $true
                }
            }
            if ($WorkspaceId) {
                $workspace = Get-WorkspaceEndpoint -WorkspaceId $WorkspaceId
                $workspaceError = $workspace.Error
                if (-not $workspaceError) {
                    $Endpoints['Log Analytics'] = @{
                        Host = $workspace.Host
                        Port = 443
                        Required = $true
                    }
                }
            }
            else {
                $notTested = @('Log Analytics was not tested: its host name starts with the workspace ID, and no -WorkspaceId was given.')
            }
        }

        $results = @{
            ServerName = $ServerName
            StartTime = Get-Date
            EndPoints = @{}
            NotTested = $notTested
            OverallStatus = 'Unknown'
            NetworkDetails = @{}
        }
    }

    process {
        try {
            # Test server reachability first
            # Windows PowerShell 5.1 returns ResponseTime and throws when no reply comes. PowerShell 7
            # returns Latency, and for a missing reply it returns another Status and does not throw.
            $pingTest = Test-Connection -ComputerName $ServerName -Count 1 -ErrorAction Stop
            $pingProperties = $pingTest.PSObject.Properties
            if ($pingProperties['Status'] -and "$($pingTest.Status)" -ne 'Success') {
                throw "Testing connection to computer '$ServerName' failed: $($pingTest.Status)"
            }
            $results.NetworkDetails.Ping = @{
                Success = $true
                ResponseTime = if ($pingProperties['ResponseTime']) { $pingTest.ResponseTime } elseif ($pingProperties['Latency']) { $pingTest.Latency } else { $null }
                Address = "$($pingTest.Address)"
            }

            # A malformed workspace ID fails its endpoint, and nothing is sent.
            if ($workspaceError) {
                $results.EndPoints['Log Analytics'] = @{
                    Name = 'Log Analytics'
                    Required = $true
                    TestResults = @(@{ Type = 'TCP'; Success = $false; ResponseTime = $null; Error = $workspaceError })
                }
            }

            # Test each endpoint
            foreach ($endpoint in $Endpoints.GetEnumerator()) {
                $testResult = @{
                    Name = $endpoint.Key
                    Required = $endpoint.Value.Required
                    TestResults = @()
                }

                # TCP Test
                    $tcpTest = New-RetryBlock -Action {
                    Test-NetConnection -ComputerName $endpoint.Value.Host -Port $endpoint.Value.Port -WarningAction SilentlyContinue
                } -RetryCount 2 -RetryDelaySeconds 5

                $testResult.TestResults += @{
                    Type = 'TCP'
                    Success = $tcpTest.Result.TcpTestSucceeded
                    ResponseTime = if ($null -ne $tcpTest.Result.PingReplyDetails -and "$($tcpTest.Result.PingReplyDetails.Status)" -eq 'Success') { $tcpTest.Result.PingReplyDetails.RoundtripTime } else { $null }
                    Error = $tcpTest.LastError
                }

                # SSL/TLS Test if TCP successful
                if ($tcpTest.Result.TcpTestSucceeded) {
                    $sslTest = Test-SslConnection -HostName $endpoint.Value.Host -Port $endpoint.Value.Port
                    $testResult.TestResults += @{
                        Type = 'SSL'
                        Success = $sslTest.Success
                        Protocol = $sslTest['Protocol']
                        Certificate = $sslTest['Certificate']
                        Error = $sslTest['Error']
                    }
                }

                $results.EndPoints[$endpoint.Key] = $testResult
            }

            # Calculate overall status. TLS counts on port 443 only: an endpoint on another port need not offer it.
            # The number is on the left, so that a port given as text is compared as a number too.
            $requiredEndpoints = $results.EndPoints.Values | Where-Object { $_.Required }
            $failedRequired = $requiredEndpoints | Where-Object {
                $passed = @($_.TestResults | Where-Object { $_.Success } | ForEach-Object { $_.Type })
                $passed -notcontains 'TCP' -or (443 -eq $Endpoints[$_.Name].Port -and $passed -notcontains 'SSL')
            }

            $results.OverallStatus = if ($failedRequired) {
                'Failed'
            }
            else {
                'Success'
            }

            # Add detailed network information if requested
            if ($DetailedOutput) {
                $results.NetworkDetails += @{
                    IPConfiguration = Get-ServerIPConfiguration -ServerName $ServerName
                    ProxySettings = Get-ProxyConfiguration -ServerName $ServerName
                    FirewallRules = Get-RelevantFirewallRules -ServerName $ServerName
                    RouteTable = Get-NetworkRoute -ServerName $ServerName
                }
            }
        }
        catch {
            $results.OverallStatus = 'Error'
            $results.Error = Convert-ErrorToObject -ErrorRecord $_
            Write-Warning "Connectivity test failed: $($_.Exception.Message)"
        }
    }

    end {
        $results.EndTime = Get-Date
        $results.Duration = $results.EndTime - $results.StartTime
        return [PSCustomObject]$results
    }
}
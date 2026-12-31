function Get-NetworkRoute {
    [CmdletBinding()]
    param ([string]$ServerName)

    try {
        $routes = Invoke-Command -ComputerName $ServerName -ScriptBlock {
            Get-NetRoute | Where-Object {
                $_.DestinationPrefix -notlike '169.254.*' -and
                $_.DestinationPrefix -notlike '224.0.0.*'
            }
        }

        return $routes | Select-Object -Property DestinationPrefix, NextHop, RouteMetric, InterfaceIndex
    }
    catch {
        Write-Error "Failed to get network routes: $_"
        return $null
    }
}

function Get-ProxyConfiguration {
    [CmdletBinding()]
    param ([string]$ServerName)

    try {
        # Without the user names and passwords; core\Get-ArcAgentConfig.ps1 defines it.
        $proxyConfig = Get-RemoteProxySetting -ServerName $ServerName

        return @{
            WinHTTPProxy = $proxyConfig.WinHTTP
            WinINetProxy = $proxyConfig.WinINet.ProxyServer
            WinINetBypass = $proxyConfig.WinINet.ProxyOverride
            EnvironmentProxy = $proxyConfig.Environment
            ProxyEnabled = $proxyConfig.WinINet.ProxyEnable -eq 1
        }
    }
    catch {
        Write-Error "Failed to get proxy configuration: $_"
        return $null
    }
}
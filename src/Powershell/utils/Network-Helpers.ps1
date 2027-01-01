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
        # Redacts on the target; defined in core\Get-ArcAgentConfig.ps1.
        $proxyConfig = Get-RemoteProxySetting -ServerName $ServerName
        if ($null -eq $proxyConfig.WinINet) { throw 'The Internet Settings key could not be read.' }

        # A server without a proxy lacks some of these values, and StrictMode refuses a missing property.
        $winINet = @{ ProxyServer = $null; ProxyOverride = $null; ProxyEnable = $null }
        foreach ($name in @($winINet.Keys)) {
            $property = $proxyConfig.WinINet.PSObject.Properties[$name]
            if ($property) { $winINet[$name] = $property.Value }
        }

        return @{
            WinHTTPProxy = $proxyConfig.WinHTTP
            WinINetProxy = $winINet.ProxyServer
            WinINetBypass = $winINet.ProxyOverride
            EnvironmentProxy = $proxyConfig.Environment
            ProxyEnabled = $winINet.ProxyEnable -eq 1
        }
    }
    catch {
        Write-Error "Failed to get proxy configuration: $_"
        return $null
    }
}
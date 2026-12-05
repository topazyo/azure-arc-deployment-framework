<#
.SYNOPSIS
Checks that a Log Analytics workspace ID is well formed and its endpoint is reachable.

.DESCRIPTION
Accepts only a workspace ID in GUID form (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx), then
tests TCP port 443 to <WorkspaceId>.ods.opinsights.azure.com from this computer. A
malformed ID is refused before any network call and is not repeated in the result. A
pass shows only that the endpoint answers on port 443 from here; it does not show that
the workspace exists or belongs to the tenant. Once its parameters bind, the function
never throws: a failed test fails the check.

.PARAMETER WorkspaceId
Log Analytics workspace ID to check.

.OUTPUTS
Hashtable with Success (bool) and Details (string).

.EXAMPLE
Test-LAWorkspace -WorkspaceId '00000000-0000-0000-0000-000000000000'
#>
function Test-LAWorkspace {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory)]
        [string]$WorkspaceId
    )

    $result = @{
        Success = $false
        Details = ''
    }

    # The ID becomes part of a host name, so accept nothing but the GUID form.
    if ($WorkspaceId -cnotmatch '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z') {
        $result.Details = 'Workspace ID is not a GUID (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx).'
        return $result
    }

    $endpoint = "$WorkspaceId.ods.opinsights.azure.com"
    try {
        $connection = @(Test-NetConnection -ComputerName $endpoint -Port 443 -WarningAction SilentlyContinue -ErrorAction Stop)
        $reached = $connection.Count -eq 1 -and $null -ne $connection[0] -and
            (@($connection[0].PSObject.Properties.Name) -contains 'TcpTestSucceeded') -and
            $connection[0].TcpTestSucceeded -eq $true
    }
    catch {
        $result.Details = "Workspace endpoint $endpoint check failed: $($_.Exception.Message)"
        return $result
    }

    $result.Success = [bool]$reached
    $result.Details = if ($reached) {
        "Workspace endpoint $endpoint reachable on port 443"
    }
    else {
        "Workspace endpoint $endpoint not reachable on port 443"
    }
    return $result
}

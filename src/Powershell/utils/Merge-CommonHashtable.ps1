<#
.SYNOPSIS
Merges an update hashtable into an existing hashtable clone.

.DESCRIPTION
Creates a clone of the original hashtable, applies the update values by key, and
returns the merged result without mutating the original input.

.PARAMETER Original
Source hashtable to clone. Required; `$null` is refused at binding.

.PARAMETER Update
Hashtable containing the new or replacement values. When it is omitted or `$null`, the
result is a clone of Original.

.OUTPUTS
Hashtable

.EXAMPLE
Merge-CommonHashtable -Original @{ Name = 'Arc'; Enabled = $true } -Update @{ Enabled = $false }
#>
function Merge-CommonHashtable {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]$Original,
        [Parameter()]
        [hashtable]$Update
    )

    $result = $Original.Clone()
    if ($null -ne $Update) {
        foreach ($key in $Update.Keys) {
            $result[$key] = $Update[$key]
        }
    }
    return $result
}

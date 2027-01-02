<#
.SYNOPSIS
Converts a report to JSON with its dates as ISO 8601 text.

.DESCRIPTION
Windows PowerShell 5.1 writes a date as "\/Date(<ms>)\/", and a date that came from Get-Date
or through a cmdlet such as Sort-Object as an object around that text. Both become ISO 8601
text here, as PowerShell 7 writes a date. JSON doubles a backslash in ordinary text, so a string in the report never has this form.

.PARAMETER InputObject
The report.

.OUTPUTS
System.String
#>
function ConvertTo-ReportJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, ValueFromPipeline)][object]$InputObject)

    process {
        $date = '"\\/Date\((-?[0-9]+)\)\\/"'
        $json = ConvertTo-Json -InputObject $InputObject -Depth 10
        $json = $json -creplace ('\{\s*"value":\s*(?<date>' + $date + ')(?:,\s*"DisplayHint":\s*(?:[0-9]+|\{[^{}]*\}))?,\s*"DateTime":\s*"(?:[^"\\]|\\.)*"\s*\}'), '${date}'
        [regex]::Replace($json, $date, {
                param($match)
                $utc = [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc).AddMilliseconds([double]$match.Groups[1].Value)
                '"' + $utc.ToLocalTime().ToString('o') + '"'
            })
    }
}

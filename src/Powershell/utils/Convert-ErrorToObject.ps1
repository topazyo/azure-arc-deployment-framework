<#
.SYNOPSIS
Converts an ErrorRecord into a structured PowerShell object.

.DESCRIPTION
Extracts message, category, error ID, invocation details, and optional stack or
inner-exception information from an ErrorRecord so callers can log or persist a
consistent error shape.

.PARAMETER ErrorRecord
PowerShell error record to convert.

.PARAMETER IncludeStackTrace
Includes the exception stack trace in the output object.

.PARAMETER IncludeInnerException
Includes nested exception information when present, as an object with Type, Message,
StackTrace (only with -IncludeStackTrace) and its own InnerException. Only the first inner
exception is followed, so an AggregateException contributes its InnerException alone.

.NOTES
InvocationInfo is $null when the record carries none (for example an ErrorRecord built
directly from an exception).

.OUTPUTS
PSCustomObject

.EXAMPLE
$errorRecord | Convert-ErrorToObject -IncludeStackTrace
#>
function Convert-ErrorToObject {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter()]
        [switch]$IncludeStackTrace,
        [Parameter()]
        [switch]$IncludeInnerException
    )

    begin {
        # An inner exception is an Exception, not an ErrorRecord, so it is converted here
        # directly instead of through Convert-ErrorToObject.
        function ConvertTo-ExceptionObject {
            param (
                [Parameter(Mandatory)]
                [System.Exception]$Exception,
                [Parameter()]
                [switch]$IncludeStackTrace
            )

            $exceptionObject = [ordered]@{
                Type = $Exception.GetType().FullName
                Message = $Exception.Message
            }
            if ($IncludeStackTrace) {
                $exceptionObject['StackTrace'] = $Exception.StackTrace
            }
            if ($Exception.InnerException) {
                $exceptionObject['InnerException'] = ConvertTo-ExceptionObject -Exception $Exception.InnerException -IncludeStackTrace:$IncludeStackTrace
            }
            [PSCustomObject]$exceptionObject
        }
    }

    process {
        $invocation = $ErrorRecord.InvocationInfo
        $errorObject = @{
            Timestamp = Get-Date
            Message = $ErrorRecord.Exception.Message
            Category = $ErrorRecord.CategoryInfo.Category
            ErrorId = $ErrorRecord.FullyQualifiedErrorId
            InvocationInfo = if ($null -ne $invocation) {
                @{
                    ScriptName = $invocation.ScriptName
                    ScriptLineNumber = $invocation.ScriptLineNumber
                    Line = $invocation.Line
                    PositionMessage = $invocation.PositionMessage
                }
            } else {
                $null
            }
            TargetObject = $ErrorRecord.TargetObject
        }

        if ($IncludeStackTrace) {
            $errorObject.StackTrace = $ErrorRecord.Exception.StackTrace
        }

        if ($IncludeInnerException -and $ErrorRecord.Exception.InnerException) {
            $errorObject.InnerException = ConvertTo-ExceptionObject -Exception $ErrorRecord.Exception.InnerException -IncludeStackTrace:$IncludeStackTrace
        }

        return [PSCustomObject]$errorObject
    }
}
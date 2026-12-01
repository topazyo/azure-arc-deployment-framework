<#
.SYNOPSIS
Runs the framework’s canonical structured error-handling workflow.

.DESCRIPTION
Converts an ErrorRecord into a structured object, optionally matches it against
known patterns, runs configured general handling steps, writes log output, and can
rethrow the original error when the caller requires a terminating failure.

.PARAMETER ErrorRecord
Error record to process.

.PARAMETER Context
Context string identifying the calling function or workflow.

.PARAMETER HandlerConfig
Pattern and general-step configuration used during handling. `Patterns` is a list of
hashtables or objects with optional `Name`, `Pattern` (a regex matched against the
message), `ExceptionType` (matched inside the error ID) and `Handler` (a script block).
`GeneralSteps` is a list of script blocks or commands; a step's `Name` is recorded only
when the step has one (a command does, a script block does not). `$null` entries are
skipped, and `$null` or an empty hashtable means no patterns and no steps.

The error counts as handled only when a handler or step returns a single result whose
`Success` member is the boolean `$true`. A string, a number, an array, a result without
`Success`, or more than one output does not count, so `-ThrowException` still rethrows.

.PARAMETER ThrowException
Rethrows the original error after handler execution when set.

.OUTPUTS
PSCustomObject

.EXAMPLE
Invoke-ErrorHandler -ErrorRecord $_ -Context 'Start-ArcTroubleshooter' -ThrowException

.NOTES
Preferred catch-block pattern for ordinary exported functions remains:
`Write-Log -Message "Operation failed: $($_.Exception.Message)" -Level Error -Component 'FunctionName'`
followed by `Write-Error -ErrorRecord $_`.
#>
function Invoke-ErrorHandler {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter()]
        [string]$Context,
        [Parameter()]
        [hashtable]$HandlerConfig = @{},
        [Parameter()]
        [switch]$ThrowException
    )

    begin {
        function Get-ErrorInfoFallback {
            param(
                [Parameter(Mandatory)]
                [System.Management.Automation.ErrorRecord]$SourceError
            )

            [PSCustomObject]@{
                Message = $SourceError.Exception.Message
                ErrorId = $SourceError.FullyQualifiedErrorId
                Category = if ($SourceError.CategoryInfo) { $SourceError.CategoryInfo.Category } else { 'NotSpecified' }
                StackTrace = $SourceError.ScriptStackTrace
            }
        }

        $handlerResult = @{
            Timestamp = Get-Date
            Context = $Context
            ErrorHandled = $false
            Actions = @()
            ErrorInfo = Get-ErrorInfoFallback -SourceError $ErrorRecord
        }

        if ($null -eq $HandlerConfig) {
            $HandlerConfig = @{}
        }

        # @() of a missing key is @($null); drop $null so no pattern or step is read from it.
        $patterns = @($HandlerConfig['Patterns'] | Where-Object { $null -ne $_ })
        $generalSteps = @($HandlerConfig['GeneralSteps'] | Where-Object { $null -ne $_ })

        Write-Log -Message "Error handler invoked for context: $Context" -Level Information
    }

    process {
        try {
            # Convert error to structured format
            $errorInfo = Convert-ErrorToObject -ErrorRecord $ErrorRecord -IncludeStackTrace -IncludeInnerException
            if (-not $errorInfo -or -not $errorInfo.PSObject.Properties['Message'] -or [string]::IsNullOrWhiteSpace([string]$errorInfo.Message)) {
                $errorInfo = Get-ErrorInfoFallback -SourceError $ErrorRecord
            }

            # Add to handler result
            $handlerResult['ErrorInfo'] = if ($errorInfo) { $errorInfo } else { $handlerResult['ErrorInfo'] }

            # Check for known error patterns
            $pattern = Find-ErrorPattern -ErrorObj $handlerResult['ErrorInfo'] -Patterns $patterns
            if ($pattern) {
                $handlerResult['Pattern'] = $pattern

                # Execute pattern-specific handler
                $patternHandler = Get-ErrorHandlerMember -InputObject $pattern -Name 'Handler'
                if ($patternHandler) {
                    $handlerAction = & $patternHandler -Error $errorInfo
                    $handlerResult.Actions += @{
                        Type = "PatternHandler"
                        Pattern = Get-ErrorHandlerMember -InputObject $pattern -Name 'Name'
                        Result = $handlerAction
                    }
                }
            }

            # Execute general error handling steps
            foreach ($step in $generalSteps) {
                $stepResult = & $step -Error $errorInfo
                $handlerResult.Actions += @{
                    Type = "GeneralHandler"
                    Step = Get-ErrorHandlerMember -InputObject $step -Name 'Name'
                    Result = $stepResult
                }
            }

            # Log error details
            Write-Log -Message "Error details: $($errorInfo.Message)" -Level Error
            Write-Log -Message "Stack trace: $($errorInfo.StackTrace)" -Level Debug

            # Determine if error was handled: only a Success member that is the boolean $true counts.
            foreach ($action in $handlerResult.Actions) {
                if ($null -eq $action.Result) {
                    continue
                }
                $actionSuccess = Get-ErrorHandlerMember -InputObject $action.Result -Name 'Success'
                if ($actionSuccess -is [bool] -and $actionSuccess) {
                    $handlerResult.ErrorHandled = $true
                    break
                }
            }

            if (-not $handlerResult.ErrorHandled -and $ThrowException) {
                throw $ErrorRecord
            }
        }
        catch {
            if (-not $handlerResult['ErrorInfo'] -or -not $handlerResult['ErrorInfo'].PSObject.Properties['Message'] -or [string]::IsNullOrWhiteSpace([string]$handlerResult['ErrorInfo'].Message)) {
                $handlerResult['ErrorInfo'] = Get-ErrorInfoFallback -SourceError $ErrorRecord
            }
            Write-Log -Message "Invoke-ErrorHandler itself failed: $($_.Exception.Message)" -Level Error -Component 'Invoke-ErrorHandler'
            if ($ThrowException) {
                throw
            }
        }
    }

    end {
        if (-not $handlerResult['ErrorInfo'] -or -not $handlerResult['ErrorInfo'].PSObject.Properties['Message'] -or [string]::IsNullOrWhiteSpace([string]$handlerResult['ErrorInfo'].Message)) {
            $handlerResult['ErrorInfo'] = Get-ErrorInfoFallback -SourceError $ErrorRecord
        }
        $handlerResult.EndTime = Get-Date
        return [PSCustomObject]$handlerResult
    }
}

function Find-ErrorPattern {
    param (
        [Parameter(Mandatory)]
        [object]$ErrorObj,
        [Parameter()]
        [array]$Patterns
    )

    foreach ($pattern in $Patterns) {
        # $ErrorObj is a PSCustomObject from Convert-ErrorToObject (has Message, ErrorId, Category).
        # Use ErrorId (FullyQualifiedErrorId) for exception-type matching — it commonly embeds the type name.
        $messagePattern = Get-ErrorHandlerMember -InputObject $pattern -Name 'Pattern'
        $exceptionType = Get-ErrorHandlerMember -InputObject $pattern -Name 'ExceptionType'
        $messageMatch = $messagePattern -and ($ErrorObj.Message -match $messagePattern)
        $typeMatch = $exceptionType -and ($ErrorObj.ErrorId -like "*$exceptionType*")
        if ($messageMatch -or $typeMatch) {
            return $pattern
        }
    }

    return $null
}

function Get-ErrorHandlerMember {
    # Reads a key of a dictionary or a property of an object, and returns $null when it is
    # absent: under the module's Set-StrictMode -Version Latest a dot-read of a missing key
    # or property throws. -InputObject is mandatory, so a $null pattern, step or result is
    # refused here instead of read. A collection value is returned whole, not unrolled, so
    # Success = @($true) stays an array and does not count as a [bool].
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [object]$InputObject,
        [Parameter(Mandatory)]
        [string]$Name
    )

    $value = $null
    if ($InputObject -is [System.Collections.IDictionary]) {
        $dictionary = [System.Collections.IDictionary]$InputObject
        if ($dictionary.Contains($Name)) {
            $value = $dictionary[$Name]
        }
    }
    else {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) {
            $value = $property.Value
        }
    }

    if ($null -eq $value) {
        return $null
    }
    return , $value
}
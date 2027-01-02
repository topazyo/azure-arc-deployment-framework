<#
.SYNOPSIS
Writes framework log entries to disk and the appropriate PowerShell output stream.

.DESCRIPTION
Normalizes log levels, resolves the effective log path, ensures the log directory
exists, writes a formatted log entry, and optionally returns the entry to the
caller. This is the standard logging helper used throughout the framework.

.PARAMETER Message
Message text to record.

.PARAMETER Level
Log severity level.

.PARAMETER Component
Component name associated with the log entry.

.PARAMETER LogPath
Target log file path.

.PARAMETER PassThru
Returns the formatted log entry string.

.OUTPUTS
String

.EXAMPLE
Write-Log -Message 'Deployment started' -Level Information -Component 'Deploy-ArcAgent'
#>
function Write-FrameworkLog {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Message,
        [Parameter()]
        [ValidateSet('Information', 'Info', 'INFO', 'Warning', 'Warn', 'WARN', 'WARNING', 'Error', 'ERROR', 'Fatal', 'FATAL', 'Debug', 'DEBUG', 'Verbose', 'VERBOSE')]
        [string]$Level = $null,
        [Parameter()]
        [string]$Component = 'General',
        [Parameter()]
        [Alias('Path')]
        [string]$LogPath = $null,
        [Parameter()]
        [switch]$PassThru
    )

    begin {
        # Precedence: explicit argument, then $global:AzureArcFramework_LogLevel /
        # _LogPath, then (path only) a caller-scope $LogPath, then the defaults below.
        # Get-Variable reads the globals without failing when they are unset, which a
        # direct $global: reference does under the module's StrictMode. The level is
        # resolved into a local: $Level keeps its ValidateSet, so assigning an unset
        # ('') or unrecognised global level to it would throw.
        $effectiveLevel = $Level
        if ([string]::IsNullOrEmpty($effectiveLevel)) {
            $effectiveLevel = [string](Get-Variable -Scope Global -Name AzureArcFramework_LogLevel -ValueOnly -ErrorAction SilentlyContinue)
        }
        if ([string]::IsNullOrEmpty($LogPath)) {
            $LogPath = Get-Variable -Scope Global -Name AzureArcFramework_LogPath -ValueOnly -ErrorAction SilentlyContinue
        }

        # Prefer a caller-provided $LogPath variable (common in script-style tools) if no path was passed
        if ([string]::IsNullOrEmpty($LogPath)) {
            $callerLogPath = Get-Variable -Name LogPath -Scope 1 -ErrorAction SilentlyContinue
            if ($callerLogPath -and -not [string]::IsNullOrEmpty($callerLogPath.Value)) {
                $LogPath = $callerLogPath.Value
            }
        }

        # Set effective defaults if parameters were not passed and global vars were not set (or null/empty)
        if ([string]::IsNullOrEmpty($LogPath)) {
            $LogPath = Join-Path $env:TEMP "AzureArcFramework/Default.log"
        }
        if ([string]::IsNullOrEmpty($effectiveLevel)) {
            $effectiveLevel = 'Information'
        }

        # Normalize common level synonyms used across scripts; anything else is Information.
        switch -Regex ($effectiveLevel) {
            '^(info|information)$' { $effectiveLevel = 'Information' }
            '^(warn|warning)$' { $effectiveLevel = 'Warning' }
            '^(err|error|fatal)$' { $effectiveLevel = 'Error' }
            '^(debug)$' { $effectiveLevel = 'Debug' }
            '^(verbose)$' { $effectiveLevel = 'Verbose' }
            default { $effectiveLevel = 'Information' }
        }

        # Ensure log directory exists
        $logDir = Split-Path $LogPath -Parent
        if (-not (Test-Path $logDir)) {
            New-Item -Path $logDir -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
        }

        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"
        $logEntry = "[{0}] [{1}] [{2}] {3}" -f $timestamp, $effectiveLevel.ToUpper(), $Component, $Message
    }

    process {
        try {
            # Write to log file
            if (Get-Command -Name Write-LogSink -ErrorAction SilentlyContinue) {
                Write-LogSink -Path $LogPath -Value $logEntry
            }
            else {
                Add-Content -Path $LogPath -Value $logEntry -Encoding UTF8
            }

            # Write to appropriate output stream
            switch ($effectiveLevel) {
                'Error' {
                    Write-Warning $Message
                    Write-Information $logEntry -InformationAction Continue
                }
                'Warning' { Write-Warning $Message }
                'Debug' { Write-Debug $Message }
                'Verbose' { Write-Verbose $Message }
                default { Write-Information $logEntry -InformationAction Continue }
            }

            if ($PassThru) {
                return $logEntry
            }
        }
        catch {
            Write-Warning "Failed to write log entry: $($_.Exception.Message)"
        }
    }
}

function Write-LogSink {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Value
    )

    Add-Content -Path $Path -Value $Value -Encoding UTF8
}

Set-Item -Path Function:Write-Log -Value ${function:Write-FrameworkLog}

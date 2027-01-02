# Start-RemediationAction.ps1
# This script executes an approved remediation action.
# Requires admin rights for registry/service changes. Use -BackupStateBeforeExecution with -BackupItems (and optional -BackupCompress/-BackupKeepUncompressed) to capture state first.
# Remediation policy (PR-49): 'Script' and 'Function' actions are refused; an 'Executable' action runs only when its RemediationActionId is listed in
# actions\allowlist.json, and then only the listed System32 file with the listed arguments. A refused action returns Status 'Failed' with a PolicyRefusal code.

Function Start-RemediationAction {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [Parameter(Mandatory=$true)]
        [PSCustomObject]$ApprovedAction, # From Get-RemediationAction.ps1, after approval

        [Parameter(Mandatory=$false)]
        [bool]$BackupStateBeforeExecution = $false,

        [Parameter(Mandatory=$false)]
        [string]$BackupPath, # Default will be constructed if not provided but backup is true

        [Parameter(Mandatory=$false)]
        [object[]]$BackupItems, # Items for Backup-OperationState -ItemsToBackup; supplied by the caller, never by rule data

        [Parameter(Mandatory=$false)]
        [string]$BackupScriptPath, # Optional override for Backup-OperationState.ps1 (must define Backup-OperationState)

        [Parameter(Mandatory=$false)]
        [switch]$BackupCompress,

        [Parameter(Mandatory=$false)]
        [switch]$BackupKeepUncompressed,

        [Parameter(Mandatory=$false)]
        [string]$ActionAllowlistPath = (Join-Path $PSScriptRoot 'actions\allowlist.json'),

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\StartRemediationAction_Activity.log"
    )

    # --- Logging Function (for script activity) ---
    function Write-ActivityLog {
        param (
            [string]$Message,
            [string]$Level = "INFO", # INFO, WARNING, ERROR, DEBUG
            [string]$Path = $LogPath
        )
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $logEntry = "[$timestamp] [$Level] $Message"
        $targetPath = if (-not [string]::IsNullOrWhiteSpace($Path)) { $Path } elseif (-not [string]::IsNullOrWhiteSpace($LogPath)) { $LogPath } else { $null }

        try {
            if (-not $targetPath) { Write-Verbose $logEntry; return }

            if ($WhatIfPreference) { Write-Verbose $logEntry; return }

            $parentPath = if (-not [string]::IsNullOrWhiteSpace($targetPath)) { Split-Path -Path $targetPath -Parent } else { $null }
            if ($parentPath -and -not (Test-Path $parentPath -PathType Container)) {
                New-Item -ItemType Directory -Path $parentPath -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -Path $targetPath -Value $logEntry -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            Write-Warning "ACTIVITY_LOG_FAIL: Failed to write to activity log file $Path. Error: $($_.Exception.Message). Logging to console instead."
            Write-Verbose $logEntry
        }
    }

    # --- Allowlist reader: the whole file is refused on any unexpected shape ---
    function Test-ExactPropertyName {
        param([object]$InputObject, [string[]]$Expected)
        $names = @($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
        if ($names.Count -ne $Expected.Count) { return $false }
        foreach ($name in $Expected) {
            if (-not ($names -ccontains $name)) { return $false }
        }
        return $true
    }

    # ConvertFrom-Json keeps the last of two identical keys and also accepts unquoted or single-quoted keys,
    # comments and NaN, so the raw text is checked first: every object key must be a double-quoted plain name,
    # no object may repeat a key (ignoring case), and outside double-quoted strings only JSON punctuation,
    # whitespace and numbers may appear (the allowlist has no true, false or null values).
    function Test-JsonKeyUnique {
        param([string]$Text)
        $objects = [System.Collections.Generic.Stack[object]]::new()
        $outside = [System.Text.StringBuilder]::new()
        $index = 0
        while ($index -lt $Text.Length) {
            $character = $Text[$index]
            if ($character -eq [char]'"') {
                [void]$outside.Append('"')
                $start = $index + 1
                $index++
                while ($index -lt $Text.Length -and $Text[$index] -ne [char]'"') {
                    if ($Text[$index] -eq [char]'\') { $index++ }
                    $index++
                }
                if ($index -ge $Text.Length) { return $false }
                $token = $Text.Substring($start, $index - $start)
                $index++
                $next = $index
                while ($next -lt $Text.Length -and [char]::IsWhiteSpace($Text[$next])) { $next++ }
                if ($next -lt $Text.Length -and $Text[$next] -eq [char]':' -and $objects.Count -gt 0) {
                    if ($token -cnotmatch '^[A-Za-z0-9_-]{1,64}\z') { return $false }
                    if (-not $objects.Peek().Add($token)) { return $false }
                }
                continue
            }
            [void]$outside.Append($character)
            if ($character -eq [char]'{') {
                $objects.Push([System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase))
            } elseif ($character -eq [char]'}') {
                if ($objects.Count -eq 0) { return $false }
                [void]$objects.Pop()
            }
            $index++
        }
        # Each double-quoted string stands as one '"'; a ':' is accepted only right after one, so every key is quoted.
        # The number is an atomic group: without it a long digit run before a stray character backtracks exponentially.
        return ($outside.ToString() -cmatch '^(?:\s|[{}\[\],]|"\s*:|"|(?>-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?))*\z')
    }

    function Read-RemediationAllowlist {
        param([string]$Path)
        $invalid = [PSCustomObject]@{ Valid = $false; Executables = $null }
        try {
            if ([string]::IsNullOrWhiteSpace($Path)) { return $invalid }
            # Resolve once against the PowerShell location, so the check and the read name the same file.
            $allowlistFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
            if (-not (Test-Path -LiteralPath $allowlistFile -PathType Leaf)) { return $invalid }
            $text = [System.IO.File]::ReadAllText($allowlistFile)
            if ([string]::IsNullOrWhiteSpace($text)) { return $invalid }
            if (-not (Test-JsonKeyUnique -Text $text)) { return $invalid }
            $document = ConvertFrom-Json -InputObject $text -ErrorAction Stop
            if ($document -isnot [System.Management.Automation.PSCustomObject]) { return $invalid }
            if (-not (Test-ExactPropertyName -InputObject $document -Expected @('schemaVersion', 'executables'))) { return $invalid }
            $version = $document.schemaVersion
            if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) { return $invalid }
            $executables = $document.executables
            if ($executables -isnot [System.Management.Automation.PSCustomObject]) { return $invalid }

            $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            foreach ($property in $executables.PSObject.Properties) {
                $entry = $property.Value
                if ($entry -isnot [System.Management.Automation.PSCustomObject]) { return $invalid }
                if (-not (Test-ExactPropertyName -InputObject $entry -Expected @('file', 'arguments'))) { return $invalid }
                $file = $entry.file
                if ($file -isnot [string] -or $file -cnotmatch '^[A-Za-z0-9_-]{1,64}\.exe\z') { return $invalid }
                $arguments = $entry.arguments
                if ($arguments -isnot [array] -or $arguments.Count -gt 16) { return $invalid }
                foreach ($argument in $arguments) {
                    if ($argument -isnot [string] -or $argument -cnotmatch '^[A-Za-z0-9/:_.=-]{1,64}\z') { return $invalid }
                }
                if ($map.ContainsKey($property.Name)) { return $invalid }
                $map[$property.Name] = [PSCustomObject]@{ File = $file; Arguments = [string[]]@($arguments) }
            }
            return [PSCustomObject]@{ Valid = $true; Executables = $map }
        }
        catch {
            return $invalid
        }
    }

    function Test-ReparsePointOnPath {
        param([string]$FullPath)
        $current = $FullPath
        while (-not [string]::IsNullOrEmpty($current)) {
            if ([System.IO.Directory]::Exists($current) -or [System.IO.File]::Exists($current)) {
                if ([System.IO.File]::GetAttributes($current) -band [System.IO.FileAttributes]::ReparsePoint) { return $true }
            }
            $parent = [System.IO.Path]::GetDirectoryName($current)
            if ([string]::Equals($parent, $current, [System.StringComparison]::OrdinalIgnoreCase)) { break }
            $current = $parent
        }
        return $false
    }

    Write-ActivityLog "Starting Start-RemediationAction script for Action ID: '$($ApprovedAction.RemediationActionId)', Title: '$($ApprovedAction.Title)'."

    if (-not $ApprovedAction -or -not $ApprovedAction.PSObject.Properties['RemediationActionId']) {
        Write-ActivityLog "Input ApprovedAction is null or invalid." -Level "ERROR"
        return [PSCustomObject]@{
            RemediationActionId = $ApprovedAction.RemediationActionId # Or "Unknown"
            Title = $ApprovedAction.Title # Or "Unknown"
            Status = "FailedInvalidInput"
            ErrorDetails = "ApprovedAction object was null or malformed."
        }
    }

    $executionStartTime = Get-Date
    $actionStatus = "Pending"
    $actionOutput = [System.Collections.Generic.List[string]]::new()
    $actionErrors = [System.Collections.Generic.List[string]]::new()
    $actionExitCode = $null
    $backupAttempted = $false
    $backupSucceeded = $false
    $actualBackupPath = $null
    $policyRefusal = $null

    $actionId = $ApprovedAction.RemediationActionId
    $typeProperty = $ApprovedAction.PSObject.Properties['ImplementationType']
    # The comma keeps a one-element array an array (an if-expression unwraps it), so the check below refuses it.
    $implementationType = if ($typeProperty) { , $typeProperty.Value } else { $null }
    $targetProperty = $ApprovedAction.PSObject.Properties['TargetScriptPath']
    $ruleTarget = if ($targetProperty -and $null -ne $targetProperty.Value) { [string]$targetProperty.Value } else { '' }

    # Default backup script: beside this file's folder, not the caller's.
    if (-not $BackupScriptPath) {
        $BackupScriptPath = Join-Path $PSScriptRoot '..\utils\Backup-OperationState.ps1'
    }

    if ($PSCmdlet.ShouldProcess($ApprovedAction.Title, "Execute Remediation (Type: $($ApprovedAction.ImplementationType))")) {
        try {
            # --- 1. Policy check: decide what may run before anything runs ---
            $launch = $null
            if ($implementationType -isnot [string]) {
                $policyRefusal = 'ImplementationTypeInvalid'
            } else {
                switch -CaseSensitive -Exact ($implementationType) {
                    'Script' { $policyRefusal = 'ScriptDisabled' }
                    'Function' { $policyRefusal = 'FunctionDisabled' }
                    'Manual' { }
                    'Executable' {
                        $allowlist = Read-RemediationAllowlist -Path $ActionAllowlistPath
                        $entry = $null
                        if (-not $allowlist.Valid) {
                            $policyRefusal = 'AllowlistInvalid'
                        } elseif ($actionId -isnot [string] -or -not $allowlist.Executables.TryGetValue($actionId, [ref]$entry)) {
                            $policyRefusal = 'ExecutableNotAllowlisted'
                        } else {
                            $fullPath = [System.IO.Path]::Combine([System.Environment]::SystemDirectory, $entry.File)
                            if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
                                $policyRefusal = 'ExecutableMissing'
                            } elseif (-not ([string]::Equals($ruleTarget, $entry.File, [System.StringComparison]::OrdinalIgnoreCase) -or
                                            [string]::Equals($ruleTarget, $fullPath, [System.StringComparison]::OrdinalIgnoreCase))) {
                                $policyRefusal = 'ExecutableTargetMismatch'
                            } else {
                                $launch = [PSCustomObject]@{ FilePath = $fullPath; Arguments = $entry.Arguments }
                            }
                        }
                    }
                    default { throw "Unsupported ImplementationType: '$implementationType'" }
                }
            }

            # --- 2. Backup: fail closed, before the action ---
            if (-not $policyRefusal -and $BackupStateBeforeExecution) {
                $backupAttempted = $true
                if ([string]::IsNullOrWhiteSpace($BackupPath)) {
                    if ($actionId -is [string] -and $actionId -cmatch '^[A-Za-z0-9_-]{1,64}\z') {
                        $actualBackupPath = "C:\ProgramData\AzureArcFramework\Backups\$($actionId)_$(Get-Date -Format 'yyyyMMddHHmmss')"
                    } else {
                        $policyRefusal = 'BackupPathInvalid'
                    }
                } else {
                    $actualBackupPath = $BackupPath
                }

                $items = @($BackupItems | Where-Object { $null -ne $_ })
                if (-not $policyRefusal -and $items.Count -eq 0) { $policyRefusal = 'BackupItemsMissing' }

                if (-not $policyRefusal) {
                    # The target must resolve to a rooted file system path; any failure here refuses the action.
                    try {
                        $targetProvider = $null
                        $targetDrive = $null
                        $resolvedTarget = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($actualBackupPath, [ref]$targetProvider, [ref]$targetDrive)
                        if ($targetProvider.Name -cne 'FileSystem' -or -not [System.IO.Path]::IsPathRooted($resolvedTarget)) { throw 'Backup target is not a file system path.' }
                        $actualBackupPath = $resolvedTarget
                        if (Test-ReparsePointOnPath -FullPath $actualBackupPath) { $policyRefusal = 'BackupTargetReparsePoint' }
                    } catch { $policyRefusal = 'BackupTargetNotWritable' }
                }
                if (-not $policyRefusal) {
                    try {
                        [void][System.IO.Directory]::CreateDirectory($actualBackupPath)
                        $writeProbe = [System.IO.Path]::Combine($actualBackupPath, ".write-probe-$([guid]::NewGuid().ToString('N'))")
                        [System.IO.File]::WriteAllText($writeProbe, '')
                        [System.IO.File]::Delete($writeProbe)
                    } catch {
                        $policyRefusal = 'BackupTargetNotWritable'
                    }
                }
                if (-not $policyRefusal -and -not (Test-Path -LiteralPath $BackupScriptPath -PathType Leaf)) { $policyRefusal = 'BackupScriptMissing' }

                if (-not $policyRefusal) {
                    $resolvedBackupScript = (Resolve-Path -LiteralPath $BackupScriptPath).ProviderPath
                    $backupParams = @{ OperationId = "Before_$actionId"; BackupPathBase = $actualBackupPath; ItemsToBackup = $items; LogPath = $LogPath; ErrorAction = 'Stop' }
                    if ($BackupCompress) { $backupParams.Compress = $true }
                    if ($BackupKeepUncompressed) { $backupParams.KeepUncompressed = $true }
                    Write-ActivityLog "Initiating backup of $($items.Count) item(s) to '$actualBackupPath' for action '$actionId'."
                    $backupOutput = $null
                    try {
                        $backupOutput = @(& {
                            param($ScriptFile, $Parameters)
                            . $ScriptFile
                            $backupCommand = Get-Command -Name 'Backup-OperationState' -CommandType Function -ErrorAction SilentlyContinue
                            if (-not $backupCommand -or -not [string]::Equals([string]$backupCommand.ScriptBlock.File, $ScriptFile, [System.StringComparison]::OrdinalIgnoreCase)) {
                                throw [System.InvalidOperationException]::new('BackupScriptInvalid')
                            }
                            Backup-OperationState @Parameters
                        } $resolvedBackupScript $backupParams)
                    } catch {
                        $policyRefusal = if ($_.Exception -is [System.InvalidOperationException] -and $_.Exception.Message -ceq 'BackupScriptInvalid') { 'BackupScriptInvalid' } else { 'BackupFailed' }
                    }
                    if (-not $policyRefusal) {
                        $summary = if ($backupOutput.Count -eq 1) { $backupOutput[0] } else { $null }
                        $statusProperty = if ($summary -is [System.Management.Automation.PSCustomObject]) { $summary.PSObject.Properties['Status'] } else { $null }
                        if ($statusProperty -and [string]::Equals([string]$statusProperty.Value, 'Success', [System.StringComparison]::Ordinal)) {
                            $backupSucceeded = $true
                            Write-ActivityLog "Backup completed for action '$actionId' to '$actualBackupPath'."
                        } else {
                            $policyRefusal = 'BackupFailed'
                        }
                    }
                }
            }

            # --- 3. Execute only what the policy allowed ---
            if ($policyRefusal) {
                Write-ActivityLog "Remediation action refused by policy: $policyRefusal." -Level "WARNING"
                $actionStatus = "Failed"
                $actionErrors.Add("Refused by remediation policy: $policyRefusal.")
            } elseif ($launch) {
                $startParams = @{ FilePath = $launch.FilePath; Wait = $true; PassThru = $true; ErrorAction = 'Stop' }
                if (@($launch.Arguments).Count -gt 0) { $startParams.ArgumentList = $launch.Arguments }
                Write-ActivityLog "Executing allowlisted executable '$($launch.FilePath)' with $(@($launch.Arguments).Count) argument(s)."
                $process = Start-Process @startParams
                if ($null -eq $process) { throw "Executable launch returned no process object." }
                $actionExitCode = $process.ExitCode
                $actionOutput.Add("Executable started. Exit Code: $actionExitCode.") # Basic output
                if ($actionExitCode -ne 0) {
                    $actionStatus = "Failed"
                    $actionErrors.Add("Executable exited with code: $actionExitCode.")
                    Write-ActivityLog "Executable failed with ExitCode: $actionExitCode" -Level "ERROR"
                } else {
                    $actionStatus = "Success"
                }
            } else {
                Write-ActivityLog "Action requires manual execution: $($ApprovedAction.Description)" -Level "INFO"
                $actionStatus = "ManualActionRequired"
                $actionOutput.Add("Manual intervention required as per description.")
            }
            Write-ActivityLog "Action '$($ApprovedAction.Title)' execution finished. Status: $actionStatus."
        } catch {
            Write-ActivityLog "Error during execution of action '$($ApprovedAction.Title)'. Error: $($_.Exception.Message)" -Level "ERROR"
            Write-ActivityLog "Stack Trace: $($_.ScriptStackTrace)" -Level "DEBUG"
            $actionStatus = "Failed"
            $actionErrors.Add($_.Exception.Message)
            $actionErrors.Add($_.ScriptStackTrace)
        }
    } else {
        Write-ActivityLog "Execution of action '$($ApprovedAction.Title)' was skipped due to ShouldProcess (e.g., -WhatIf)." -Level "INFO"
        $actionStatus = "SkippedWhatIf"
        $actionOutput.Add("Execution skipped by -WhatIf or user choice.")
    }

    $executionEndTime = Get-Date
    $result = [PSCustomObject]@{
        RemediationActionId   = $ApprovedAction.RemediationActionId
        Title                 = $ApprovedAction.Title
        ImplementationType    = $ApprovedAction.ImplementationType
        ExecutionStartTime    = $executionStartTime
        ExecutionEndTime      = $executionEndTime
        DurationSeconds       = ($executionEndTime - $executionStartTime).TotalSeconds
        Status                = $actionStatus
        Output                = $actionOutput -join [System.Environment]::NewLine
        Errors                = $actionErrors -join [System.Environment]::NewLine
        ExitCode              = $actionExitCode # Relevant for executables
        BackupPerformed       = $backupAttempted
        BackupSuccessful      = $backupSucceeded
        BackupPathUsed        = $actualBackupPath
        BackupCompressRequested = [bool]$BackupCompress
        BackupKeepUncompressedRequested = [bool]$BackupKeepUncompressed
        PolicyRefusal         = $policyRefusal
    }

    Write-ActivityLog "Start-RemediationAction script finished. Final Status: $actionStatus for Action ID '$($ApprovedAction.RemediationActionId)'."
    return $result
}

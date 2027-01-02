<##
.SYNOPSIS
Gets predictive analysis results for a server through the Python AI engine.

.DESCRIPTION
Invokes invoke_ai_engine.py through the PowerShell-to-Python subprocess boundary,
validates the script and Python runtime, and returns parsed JSON results annotated
with PowerShell context fields such as the server name, analysis type, and
correlation identifier.

.PARAMETER ServerName
Target server name passed to the Python AI engine.

.PARAMETER AnalysisType
Analysis mode to request from the AI engine.

.PARAMETER PythonExecutable
Python executable to use for the subprocess invocation. A name that resolves to a .bat or
.cmd file (for example a pyenv-win shim) is refused, because cmd.exe does not honour the
argument quoting; pass the path of python.exe instead. A name found on PATH is launched by
the full path it resolved to.

.PARAMETER ScriptPath
Optional explicit path to invoke_ai_engine.py.

.PARAMETER AIModelDirectory
Optional model directory for the Python engine; when omitted or blank, models_placeholder beside
the engine script. The engine unpickles the model files, so on Windows an existing directory is
refused before the engine starts unless the directory, its parent and each *.pkl entry are owned
by Administrators, SYSTEM, TrustedInstaller or the current user; no other principal (CREATOR OWNER
aside) may write data, add files or folders, change permissions or take ownership there; none is a
junction, symbolic link or other reparse point; and every one of their ACLs can be read. There, a
path that is not a plain local path (drive-relative, starting with \ or /, holding a ':' after the drive
letter or a control character) is refused as well, so a UNC path is refused, and so is a path on a
drive letter mapped to a network share. On Windows,
-AIModelDirectory reaches the engine as the full path that was checked, and the default directory
is passed only when it exists.

.PARAMETER AIConfigPath
Optional configuration path forwarded to the Python engine.

.PARAMETER ServerData
Optional telemetry for the server, sent to the engine as one --serverdatajson argument (the
fields are described under --serverdatajson in docs/CLI-Reference.md). Values must be flat:
strings, numbers, booleans or $null; a [datetime] or [datetimeoffset] is sent as an ISO 8601
string. A nested hashtable, an array, any other object, NaN and infinity are refused before
the engine starts, and so is JSON longer than 8192 characters; a refused payload reaches no
process. server_name_id is filled from -ServerName; a server_name_id key that names another
server is refused. The hashtable you pass is not changed. When omitted, the engine uses the
server name and the current time.

.PARAMETER TimeoutSeconds
Maximum runtime allowed for the Python process.

.PARAMETER MaxRetries
Number of times a timed-out engine run is started again. A run that finishes is not started
again, whatever its exit code.

.PARAMETER CorrelationId
Optional cross-process tracing identifier. One is generated when omitted.

.OUTPUTS
PSCustomObject

.EXAMPLE
Get-PredictiveInsights -ServerName 'SERVER01' -AnalysisType Full -AIConfigPath '.\src\config\ai_config.json'

.EXAMPLE
Get-PredictiveInsights -ServerName 'SERVER01' -ServerData @{ cpu_usage = 0.75; memory_usage = 0.6; error_count = 2 }

.NOTES
Stdout from the Python CLI must remain JSON-only because callers parse it directly.
#>
function Get-PredictiveInsights {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerName,

        [Parameter()]
        [ValidateSet("Full", "Health", "Failure", "Anomaly")]
        [string]$AnalysisType = "Full",

        [Parameter()]
        [string]$PythonExecutable = "python", # Or "python3". User can specify full path.

        [Parameter()]
        [string]$ScriptPath, # Optional: Full path to invoke_ai_engine.py. If not provided, script will try to find it.

        [Parameter()]
        [string]$AIModelDirectory, # To pass to invoke_ai_engine.py --modeldir

        [Parameter()]
        [string]$AIConfigPath,     # To pass to invoke_ai_engine.py --configpath

        [Parameter()]
        [ValidateRange(10, 600)]
        [int]$TimeoutSeconds = 120,  # RESIL-001: max seconds before Python process is killed

        [Parameter()]
        [ValidateRange(0, 5)]
        [int]$MaxRetries = 2,        # RESIL-002: retries after a timeout only (AR-89)

        [Parameter()]
        [string]$CorrelationId,      # DEBT-SEC-025: cross-process tracing ID (auto-generated if not supplied)

        # Declared last so that the positions of the parameters above do not move.
        [Parameter()]
        [hashtable]$ServerData       # To pass to invoke_ai_engine.py --serverdatajson (AR-18)
    )

    begin {
        function Write-PredictiveInsightsLog {
            [CmdletBinding()]
            param(
                [Parameter(Mandatory)]
                [string]$Message,
                [Parameter()]
                [string]$Level = 'Information',
                [Parameter()]
                [string]$Component = 'Get-PredictiveInsights'
            )

            if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) {
                Write-Log -Message $Message -Level $Level -Component $Component
                return
            }

            Write-Verbose "[$Component][$Level] $Message"
        }

        # The engine's stderr is text for the log and the error message and is never parsed as JSON
        # (AGENTS section 8 S8.5, decision D-6). Each line is trimmed and loses its CSI escape
        # sequences, its control characters and U+FFFE/U+FFFF, so that one engine line is one log
        # entry and reaches no terminal or XML writer as one of those characters.
        function ConvertTo-PredictiveInsightsStderrLine {
            param([AllowNull()][AllowEmptyString()][string]$Text)
            foreach ($rawLine in ([string]$Text -split "`n")) {
                $clean = ($rawLine -replace '\x1b\[[0-?]*[ -/]*[@-~]', '' -replace '[\x00-\x1f\x7f-\x9f\ufffe\uffff]', ' ').Trim()
                if ($clean.Length -gt 0) { $clean }
            }
        }

        # A successful run with the test models wrote about 320 lines of Python logging, so at most
        # the last 100 lines are logged, after one entry counting the lines skipped.
        function Write-PredictiveInsightsStderr {
            param([string[]]$Line, [string]$Level, [string]$Id)
            $limit = 100
            $kept = @($Line)
            if ($kept.Count -gt $limit) {
                $note = "AI Engine stderr (CorrelationId: $Id): $($kept.Count - $limit) earlier line(s) not logged"
                Write-PredictiveInsightsLog -Message $note -Level $Level -Component 'Get-PredictiveInsights'
                $kept = $kept[($kept.Count - $limit)..($kept.Count - 1)]
            }
            foreach ($entry in $kept) {
                Write-PredictiveInsightsLog -Message "AI Engine stderr (CorrelationId: $Id): $entry" `
                    -Level $Level -Component 'Get-PredictiveInsights'
            }
        }

        # The text a failed run's error carries: the lines joined by spaces, at most the last 1000
        # characters. A cut that splits a character pair drops the stray half, which .NET's XmlWriter
        # refuses.
        function Get-PredictiveInsightsStderrTail {
            param([string[]]$Line)
            $text = @($Line) -join ' '
            if ($text.Length -gt 1000) {
                $text = $text.Substring($text.Length - 1000)
                if ([char]::IsLowSurrogate($text[0])) { $text = $text.Substring(1) }
                $text = '...' + $text
            }
            $text
        }

        # A batch file, a quoted name or a control character is refused before anything starts,
        # even the version probe, and exactly the file that was checked is launched. The check is
        # utils\Resolve-NativeExecutable.ps1, shared with Start-AIRemediationWorkflow (PR-117); a
        # refusal is logged with the message it throws.
        function Resolve-PythonExecutable {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

            try {
                Resolve-NativeExecutable -Name $Name
            }
            catch {
                Write-PredictiveInsightsLog -Message $_.Exception.Message -Level Error -Component 'Get-PredictiveInsights'
                throw
            }
        }

        # -ServerData becomes the --serverdatajson payload (AR-18). The engine's schema requires
        # server_name_id and has scalar fields only, so the payload is a new dictionary: the
        # caller's hashtable is never changed, server_name_id is always -ServerName, and only
        # flat scalar values are copied. Entries are read through the enumerator because a key
        # named Keys hides the Hashtable's Keys property. A value's PowerShell wrapper is
        # dropped, because ConvertTo-Json would send its note properties as a nested object.
        # Messages name the key and the type, never the value.
        function ConvertTo-ServerDataJson {
            param(
                [Parameter(Mandatory)][hashtable]$Data,
                [Parameter(Mandatory)][string]$Name
            )

            $payload = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
            $payload['server_name_id'] = $Name
            foreach ($entry in $Data.GetEnumerator()) {
                $key = $entry.Key
                $value = $entry.Value
                if ($null -ne $value) { $value = $value.psobject.BaseObject }
                if ($key -isnot [string]) {
                    throw "ServerData has a key of type '$($key.GetType().FullName)'; every key must be a string."
                }
                # Ordinal, ignoring case only: PowerShell's -ieq and -ne compare by culture, which
                # treats a zero-width space as absent.
                if ([string]::Equals($key, 'server_name_id', [System.StringComparison]::OrdinalIgnoreCase)) {
                    # Server names compare case-insensitively; the exact key already holds -ServerName.
                    if (-not [string]::Equals([string]$value, $Name, [System.StringComparison]::OrdinalIgnoreCase)) {
                        throw "ServerData key '$key' does not match -ServerName; omit it or pass the same server name."
                    }
                    continue
                }
                if ($value -is [datetime] -or $value -is [datetimeoffset]) {
                    $value = $value.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                }
                elseif (($value -is [double] -or $value -is [single]) -and ([double]::IsNaN($value) -or [double]::IsInfinity($value))) {
                    throw "ServerData key '$key' is NaN or infinite; send a finite number."
                }
                elseif ($null -ne $value -and -not ($value -is [string] -or $value -is [bool] -or
                        $value -is [byte] -or $value -is [sbyte] -or $value -is [int16] -or $value -is [uint16] -or
                        $value -is [int] -or $value -is [uint32] -or $value -is [long] -or $value -is [uint64] -or
                        $value -is [single] -or $value -is [double] -or $value -is [decimal])) {
                    throw "ServerData key '$key' holds a $($value.GetType().FullName); only strings, numbers, booleans, dates and `$null are sent."
                }
                $payload[$key] = $value
            }

            $json = ConvertTo-Json -InputObject $payload -Compress -Depth 8
            # Well below the ~32K Windows command-line limit: the argument quoting at most doubles
            # the JSON, which leaves room for the script, model and config paths.
            if ($json.Length -gt 8192) {
                throw "ServerData serializes to $($json.Length) characters; the limit is 8192."
            }
            return $json
        }

        Write-Verbose "Starting Get-PredictiveInsights for server '$ServerName' with analysis type '$AnalysisType'."

        # A caller that silences errors goes on after a throw. So where a later statement could still act,
        # a return follows, in an if of its own: Windows PowerShell 5.1 can skip the rest of the block that
        # holds the throw. A return in begin does not stop process, which therefore tests both flags.
        $pythonFound = $false
        $engineFound = $false
        $aiEngineScript = $ScriptPath
        if ($aiEngineScript) {
            $engineFound = Test-Path $aiEngineScript
            if (-not $engineFound) {
                Write-PredictiveInsightsLog -Message "AI Engine script 'invoke_ai_engine.py' not found at '$aiEngineScript'. Please specify correct path via -ScriptPath." `
                    -Level Error -Component 'Get-PredictiveInsights'
                throw "AI Engine script not found."
            }
        }
        else {
            # The module sets PythonRoot for its installed or repository layout (AR-23). This file
            # dot-sourced on its own falls back to the repository's src\Python beside it.
            $pythonRoot = Get-Variable -Name PythonRoot -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            if (-not $pythonRoot) { $pythonRoot = Join-Path $PSScriptRoot '..\..\Python' }
            $aiEngineScript = [System.IO.Path]::GetFullPath((Join-Path $pythonRoot 'invoke_ai_engine.py'))

            $engineFound = Test-Path $aiEngineScript
            if (-not $engineFound) {
                Write-PredictiveInsightsLog -Message "AI Engine script 'invoke_ai_engine.py' not found at '$aiEngineScript'. Please specify correct path via -ScriptPath." `
                    -Level Error -Component 'Get-PredictiveInsights'
                throw "AI Engine script not found."
            }
        }
        if (-not $engineFound) { return }
        Write-Verbose "Using AI Engine script at '$aiEngineScript'."

        # Check for the Python executable: probe the name as given, then python3 for the default.
        # -ErrorAction SilentlyContinue silences a refusal's throw that no try encloses; the check then
        # returns nothing, and that probe does not run (PR-117).
        $checkedName = Resolve-PythonExecutable -Name $PythonExecutable
        if ($null -eq $checkedName) { return }  # refused, so python3 is not tried either

        # Windows PowerShell 5.1 turns redirected stderr into an error under 'Stop' or 'Ignore', which
        # ends a probe of a launcher that writes its version there. So each probe runs under 'Continue'.
        $callerPreference = $ErrorActionPreference
        try {
            if ($null -ne $checkedName) {
                $ErrorActionPreference = 'Continue'
                & $PythonExecutable --version 2>$null | Out-Null
                if ($? -or $LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE) { $pythonFound = $true }
            }
        } catch { Write-Verbose "Primary Python probe failed for '$PythonExecutable'." }
        finally { $ErrorActionPreference = $callerPreference }

        if (-not $pythonFound -and $PythonExecutable -eq "python") {
            $checkedFallback = Resolve-PythonExecutable -Name 'python3'
            try {
                if ($null -ne $checkedFallback) {
                    $ErrorActionPreference = 'Continue'
                    & python3 --version 2>$null | Out-Null
                    if ($? -or $LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE) {
                        $PythonExecutable = "python3"
                        $pythonFound = $true
                        Write-Verbose "Defaulted to 'python3'."
                    }
                }
            } catch { Write-Verbose "Fallback python3 probe failed." }
            finally { $ErrorActionPreference = $callerPreference }
        }

        if (-not $pythonFound) {
            Write-PredictiveInsightsLog -Message "Python executable '$PythonExecutable' (and 'python3' if default) not found or not working. Please ensure Python is installed and in PATH, or specify the full path." `
                -Level Error -Component 'Get-PredictiveInsights'
            throw "Python executable not found."
        }
        Write-Verbose "Using Python executable '$PythonExecutable'."
        # The probes above ran the name as given; launch the file the batch check resolved.
        $pythonLaunchPath = Resolve-PythonExecutable -Name $PythonExecutable

        # DEBT-SEC-025: Generate correlation ID if not supplied so PS↔Python calls can be traced
        if ([string]::IsNullOrWhiteSpace($CorrelationId)) {
            $CorrelationId = [System.Guid]::NewGuid().ToString('N').Substring(0, 16)
        }
        Write-Verbose "Correlation ID: $CorrelationId"
    }

    process {
        # Reached when the caller silences a throw above: without its script the engine must not start,
        # and a refused Python must not start.
        if (-not ($engineFound -and $pythonFound)) { return }
        Write-Verbose "Retrieving predictive insights for server '$ServerName' (Analysis: $AnalysisType)..."

        # AR-63 (PR-66): the engine unpickles the model files, and unpickling runs code, so the model
        # directory (-AIModelDirectory, or models_placeholder beside the engine) is checked by
        # utils\Test-ModelDirectoryTrust.ps1 before the engine starts; -AIModelDirectory, and a default
        # directory that exists, reach the engine as the full path that was checked. Only one result object whose Status is Trusted or Missing with a path,
        # or NotChecked, lets the engine start; any other result, the helper missing included, is a
        # refusal. The refusal returns after its throw: under -ErrorAction SilentlyContinue or
        # $ErrorActionPreference SilentlyContinue a throw does not stop this function (PR-66 probe P5).
        $modelDirectoryGiven = -not [string]::IsNullOrWhiteSpace($AIModelDirectory)
        $modelDirectory = if ($modelDirectoryGiven) { $AIModelDirectory } else {
            [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($aiEngineScript), 'models_placeholder')
        }
        $modelDirectoryTrust = Test-ModelDirectoryTrust -Path $modelDirectory
        $trustStatus = ''
        $trustPath = ''
        $trustReason = "the model directory check gave no usable result for '$modelDirectory'."
        # A hashtable, a string or several results carry no Status property here, so they refuse.
        if ($null -ne $modelDirectoryTrust) {
            $statusProperty = $modelDirectoryTrust.PSObject.Properties['Status']
            $pathProperty = $modelDirectoryTrust.PSObject.Properties['Path']
            $reasonProperty = $modelDirectoryTrust.PSObject.Properties['Reason']
            if ($null -ne $statusProperty) { $trustStatus = [string]$statusProperty.Value }
            if ($null -ne $pathProperty) { $trustPath = [string]$pathProperty.Value }
            if ($null -ne $reasonProperty -and -not [string]::IsNullOrWhiteSpace([string]$reasonProperty.Value)) { $trustReason = [string]$reasonProperty.Value }
        }
        $trustNotChecked = [string]::Equals($trustStatus, 'NotChecked', [System.StringComparison]::Ordinal)
        $trustLaunchable = ([string]::Equals($trustStatus, 'Trusted', [System.StringComparison]::Ordinal) -or
            [string]::Equals($trustStatus, 'Missing', [System.StringComparison]::Ordinal)) -and -not [string]::IsNullOrWhiteSpace($trustPath)
        if (-not ($trustLaunchable -or $trustNotChecked)) {
            $refusal = "AI model directory refused: $trustReason"
            Write-PredictiveInsightsLog -Message $refusal -Level Error -Component 'Get-PredictiveInsights'
            throw $refusal
        }
        if (-not ($trustLaunchable -or $trustNotChecked)) { return }

        $argv = @($aiEngineScript, '--servername', $ServerName, '--analysistype', $AnalysisType)
        if ($trustNotChecked) {
            if ($modelDirectoryGiven) { $argv += @('--modeldir', $AIModelDirectory) }
        }
        elseif ($modelDirectoryGiven -or [string]::Equals($trustStatus, 'Trusted', [System.StringComparison]::Ordinal)) {
            $argv += @('--modeldir', $trustPath)
        }
        if ($AIConfigPath) {
            $argv += @('--configpath', $AIConfigPath)
        }
        # The Verbose line below shows the payload's length, not the telemetry itself.
        $displayArgv = $argv
        if ($null -ne $ServerData) {
            # Caught, then thrown outside the catch: a silenced throw in the helper would not stop this call.
            $refused = $null
            try { $serverDataJson = ConvertTo-ServerDataJson -Data $ServerData -Name $ServerName } catch { $refused = $_ }
            if ($null -ne $refused) { throw $refused }
            if ($null -ne $refused) { return }
            $argv += @('--serverdatajson', $serverDataJson)
            $displayArgv += @('--serverdatajson', "<$($serverDataJson.Length) characters>")
        }
        $argv += @('--correlation-id', $CorrelationId)  # DEBT-SEC-025
        $displayArgv += @('--correlation-id', $CorrelationId)

        # One string quoted for the C runtime's argv rules (AR-17): a quote or a trailing
        # backslash in a value can no longer split it or swallow the next argument. Built once,
        # before the retry loop, so a refused value (a NUL character) stops the call here,
        # before any process starts.
        $refused = $null
        try { $arguments = ConvertTo-NativeArgumentString -Argument $argv } catch { $refused = $_ }
        if ($null -ne $refused) { throw $refused }
        if ($null -ne $refused) { return }

        Write-Verbose "Executing: $PythonExecutable $(ConvertTo-NativeArgumentString -Argument $displayArgv) (Timeout: ${TimeoutSeconds}s, MaxRetries: $MaxRetries)"

        # RESIL-001 + RESIL-002: timeout-aware invocation; only a timed-out run is retried
        $maxAttempts  = $MaxRetries + 1
        $attempt      = 0
        $timedOut     = $false
        $stdOut       = ''
        $stdErr       = ''
        $process      = $null
        $launchFailed = $false

        do {
            $attempt++
            $timedOut    = $false
            # Random names: the caller chooses the correlation ID, which can hold characters that a
            # file name cannot and can be the same in two calls that run at the same time.
            $fileId      = [System.Guid]::NewGuid().ToString('N')
            $stdOutFile  = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "arc_stdout_$fileId.txt")
            $stdErrFile  = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "arc_stderr_$fileId.txt")

            # A launch failure ends the call. The flag ends it also when the caller silences the
            # throw; $process can still hold an earlier run that timed out.
            try {
                $process = Start-PredictiveInsightsProcess -FilePath $pythonLaunchPath -ArgumentList $arguments `
                    -RedirectStandardOutput $stdOutFile `
                    -RedirectStandardError  $stdErrFile `
                    -ErrorAction Stop

                $completed = $process.WaitForExit($TimeoutSeconds * 1000)
                if (-not $completed) {
                    $timedOut = $true
                    try { $process.Kill() } catch { Write-Verbose "Failed to terminate timed-out AI Engine process cleanly: $($_.Exception.Message)" }
                }
                # A process that the engine started can hold the streams open after the engine has
                # ended, so the wait for the copies has a limit. Test mocks are not a Process.
                if ($process -is [System.Diagnostics.Process]) {
                    $copied = [System.Threading.Tasks.Task]::WhenAll($process.OutputCopy).AsyncWaitHandle.WaitOne(5000)
                    # A copy that failed (a full disk, for one) ends the call: a retry would fail too.
                    # Tested before the files are closed, because a close can fail too and would hide this error.
                    foreach ($copy in $process.OutputCopy) { if ($copy.IsFaulted) { throw $copy.Exception.GetBaseException() } }
                    # Not guarded: the last bytes are written here, and a full disk can show up first.
                    foreach ($file in $process.OutputFile) { $file.Dispose() }
                    if (-not $copied) { Write-Verbose "AI Engine output not read to its end: another process holds it open (CorrelationId: $CorrelationId)." }
                }

                $stdOut = Get-Content -LiteralPath $stdOutFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                # No -Encoding: Python can write this stream in the ANSI code page, which 5.1 reads by default.
                $stdErr = Get-Content -LiteralPath $stdErrFile -Raw -ErrorAction SilentlyContinue
                if ($null -eq $stdOut) { $stdOut = '' }
                if ($null -eq $stdErr) { $stdErr = '' }
            }
            catch {
                $launchFailed = $true
                throw
            }
            finally {
                # Also runs when the user stops the command. Each step has its own guard, so that one that
                # fails neither hides the first error nor skips the others.
                if ($process -is [System.Diagnostics.Process]) {
                    foreach ($file in $process.OutputFile) {
                        try { $file.Dispose() } catch { Write-Verbose "An AI Engine output file was not closed cleanly: $($_.Exception.Message)" }
                    }
                }
                foreach ($path in $stdOutFile, $stdErrFile) {
                    try { Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue } catch { Write-Verbose "An AI Engine output file was not removed: $($_.Exception.Message)" }
                }
            }

            if ($timedOut) {
                Write-PredictiveInsightsLog -Message "AI Engine timed out after $TimeoutSeconds seconds (attempt $attempt/$maxAttempts, CorrelationId: $CorrelationId)" `
                    -Level Warning -Component 'Get-PredictiveInsights'
                if ($attempt -lt $maxAttempts) {
                    $delay = [int][Math]::Pow(2, $attempt)
                    Write-Verbose "Retrying after ${delay}s (timeout, attempt $attempt/$maxAttempts)..."
                    Start-Sleep -Seconds $delay
                    continue
                }
                throw "AI Engine timed out after $TimeoutSeconds seconds (CorrelationId: $CorrelationId)."
            }
            if ($timedOut) { return }

            break  # A run that finished is not run again, whatever its exit code (AR-89).
        } while ($attempt -lt $maxAttempts -and -not $launchFailed)
        if ($launchFailed) { return }

        $stdErrLines = @(ConvertTo-PredictiveInsightsStderrLine -Text $stdErr)

        if ($process.ExitCode -ne 0) {
            Write-PredictiveInsightsLog -Message "AI Engine failed (exit $($process.ExitCode), CorrelationId: $CorrelationId)" `
                -Level Error -Component 'Get-PredictiveInsights'
            Write-PredictiveInsightsStderr -Line $stdErrLines -Level Error -Id $CorrelationId  # exit code not 0
            $failure = "AI Engine script failed with exit code $($process.ExitCode) (CorrelationId: $CorrelationId)"
            if ($stdErrLines.Count -gt 0) {
                throw "${failure}: $(Get-PredictiveInsightsStderrTail -Line $stdErrLines)"
            }
            throw "$failure."
        }
        if ($process.ExitCode -ne 0) { return }

        if ([string]::IsNullOrWhiteSpace($stdOut)) {
            Write-PredictiveInsightsLog -Message "AI Engine returned no output (CorrelationId: $CorrelationId)" `
                -Level Error -Component 'Get-PredictiveInsights'
            Write-PredictiveInsightsStderr -Line $stdErrLines -Level Error -Id $CorrelationId  # empty stdout
            throw "AI Engine returned empty output."
        }
        if ([string]::IsNullOrWhiteSpace($stdOut)) { return }

        $parsed = $false
        try {
            $insights = $stdOut | ConvertFrom-Json -ErrorAction Stop
            Write-Verbose "Successfully parsed JSON response from AI Engine."
            # Add server name, analysis type and correlation ID from PS parameters for consistency
            $insights | Add-Member -MemberType NoteProperty -Name 'PSServerName'      -Value $ServerName    -Force
            $insights | Add-Member -MemberType NoteProperty -Name 'PSAnalysisType'    -Value $AnalysisType  -Force
            $insights | Add-Member -MemberType NoteProperty -Name 'PSCorrelationId'   -Value $CorrelationId -Force
            $parsed = $true
        }
        catch {
            Write-PredictiveInsightsLog -Message "Failed to parse JSON response from AI Engine (CorrelationId: $CorrelationId)" `
                -Level Error -Component 'Get-PredictiveInsights'
            Write-PredictiveInsightsStderr -Line $stdErrLines -Level Error -Id $CorrelationId  # stdout not JSON
            Write-Verbose "JSON parsing details: $($_.Exception.Message)"
            throw "JSON parsing failed."
        }
        if (-not $parsed) { return }

        # The result is valid here: a logger that fails (an unusable log path, for one) costs a
        # warning, not the result. At base this path wrote no log entry.
        try {
            Write-PredictiveInsightsStderr -Line $stdErrLines -Level Verbose -Id $CorrelationId  # parsed result
        }
        catch {
            Write-Warning "AI Engine stderr could not be logged (CorrelationId: $CorrelationId): $($_.Exception.Message)"
        }
        return $insights
    }

    end {
        Write-Verbose "Finished Get-PredictiveInsights for server '$ServerName' (CorrelationId: $CorrelationId)."
    }
}

# Starts the engine, sends its two output streams to files and returns the process at once.
# Not Start-Process -PassThru: on Windows PowerShell 5.1 that loses the exit code of a process that
# ends before its handle is opened. [Process]::Start opens the handle itself.
# The returned process carries OutputCopy, the two tasks that copy the streams, and OutputFile, the
# two open files. The caller waits for both tasks, then closes the files.
function Start-PredictiveInsightsProcess {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$RedirectStandardOutput,
        [Parameter(Mandatory)][string]$RedirectStandardError
    )

    if (-not $PSCmdlet.ShouldProcess($FilePath, 'Start process')) { return }

    $start = New-Object -TypeName System.Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = $ArgumentList -join ' '
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    # Set-Location does not change the directory of this process, which the engine would get.
    $start.WorkingDirectory = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath

    $files = @()
    try {
        $files += [System.IO.File]::Create($RedirectStandardOutput)
        $files += [System.IO.File]::Create($RedirectStandardError)
        $process = [System.Diagnostics.Process]::Start($start)
    }
    catch {
        foreach ($file in $files) { $file.Dispose() }
        throw
    }

    # Both copies run at the same time: an engine that fills one pipe waits until it is read.
    $copies = [System.Threading.Tasks.Task[]]@(
        $process.StandardOutput.BaseStream.CopyToAsync($files[0])
        $process.StandardError.BaseStream.CopyToAsync($files[1])
    )
    $process | Add-Member -PassThru -NotePropertyMembers @{
        OutputCopy = $copies
        OutputFile = $files
    }
}

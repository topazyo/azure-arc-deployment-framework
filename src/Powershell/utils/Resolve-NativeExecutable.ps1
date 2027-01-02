# CreateProcess starts a .bat or .cmd file through cmd.exe, which does not parse the quoting that
# ConvertTo-NativeArgumentString applies, so a crafted argument could run a command (PR-51). Callers
# that launch Python pass the name through this function before anything starts, even a version
# probe, and launch exactly the file it returns. Shared by Get-PredictiveInsights and
# Start-AIRemediationWorkflow (PR-117).
#
# Windows drops trailing dots and whitespace from a file name, Unicode spaces such as U+2002 included,
# and Start-Process expands wildcards, so 'python.bat.', 'python.bat<U+2002>' and 'python.?at' all
# start python.bat (measured for PR-117 on pwsh 7.6 and Windows PowerShell 5.1). The name is therefore
# checked as given and as Get-Command resolves it (for each wildcard spelling measured, Get-Command
# resolved the file Start-Process started), each with trailing dots and whitespace removed.
# A name holding a control character (U+0000-U+001F, U+007F-U+009F) is refused first: Windows
# file names cannot hold U+0000-U+001F, Windows PowerShell 5.1 started 'python.bat<TAB>' while
# Get-Command resolved nothing, and the refusal never echoes such a name into a message or a log.
# A double quote is refused next, before the name is resolved, and a returned path holding a
# wildcard character last.
function Resolve-NativeExecutable {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    if ($Name -match '[\x00-\x1F\x7F-\x9F]') {
        throw 'Python executable contains a control character; pass the path of python.exe.'
    }
    if ([string]::IsNullOrWhiteSpace($Name)) { return $Name }
    # A quoted name hides its extension from the check below and from Get-Command, yet Start-Process
    # still starts the file it names.
    if ($Name.Contains('"')) {
        throw "Python executable '$Name' contains a double quote, which no Windows file name can contain; pass the path of python.exe without quotes."
    }

    $application = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $candidates = @($Name)
    if ($application) { $candidates += $application.Source }
    foreach ($candidate in $candidates) {
        # .NET's \s matches Unicode spaces as well (U+00A0, U+1680, U+2000-U+200A and U+3000 among them);
        # Start-Process started python.bat with U+00A0, U+1680, U+2002 or U+3000 appended.
        $trimmed = [regex]::Replace($candidate, '[\s.]+\z', '')
        if ($trimmed -match '\.(bat|cmd)\z') {
            throw "Python executable '$candidate' is a batch file; cmd.exe does not honour the argument quoting, so pass the path of python.exe."
        }
    }
    # Start-AIRemediationWorkflow passes the returned path to Start-Process, which expands wildcard characters again: Windows
    # PowerShell 5.1 resolved 'python.`[b`]at' to a file literally named 'python.[b]at', and Start-Process
    # then started python.bat beside it (PR-117). A path holding one is refused.
    $resolved = if ($application) { $application.Source } else { $Name }
    if ($resolved -match '[*?\[\]]') {
        throw "Python executable '$resolved' holds a wildcard character (*, ?, [ or ]), which could make another file start; pass the path of python.exe."
    }
    return $resolved
}

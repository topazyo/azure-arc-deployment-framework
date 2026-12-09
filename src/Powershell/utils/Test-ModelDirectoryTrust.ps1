# The AI engine unpickles the model files in its model directory, and unpickling runs code, so a
# directory that someone other than an administrator, SYSTEM, TrustedInstaller or the current user can
# write to lets that someone run code as the caller (AR-63, PR-66). Get-PredictiveInsights and
# Start-AIRemediationWorkflow check the directory with this function before the engine starts, and pass
# the engine the full path that was checked.
#
# The function does not throw: a failure of a read it makes is a refusal, returned as a value, so the
# caller's -ErrorAction or $ErrorActionPreference does not decide whether the engine starts. It returns
# one object:
#   Status  'Trusted'     the directory, its parent and each *.pkl entry passed;
#           'Missing'     the path is not an existing directory (the engine reports it);
#           'Refused'     a check failed, or the path or an ACL could not be read;
#           'NotChecked'  not Windows (POSIX permissions are plan card PR-67's, in Python).
#   Path    the full path that was checked ($null when the path was refused before it was resolved).
#   Reason  why it was refused, naming the path; never an exception's own text.
#
# Principals are compared as SIDs, so the check does not depend on the display language. Existence,
# attributes and the *.pkl listing are read through .NET, which takes no wildcards. Get-Acl on a
# junction or symbolic link returns the link's own ACL, not its target's (PR-66 probe), so the
# directory, its parent and each *.pkl entry must not be reparse points.
function Test-ModelDirectoryTrust {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)

    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        return [pscustomobject]@{ Status = 'NotChecked'; Path = $Path; Reason = '' }
    }

    # A path holding U+0000-U+001F (no Windows file name holds these) or U+007F-U+009F is refused on both
    # editions, without echoing it into the reason: for a trailing TAB, Windows PowerShell 5.1's
    # GetFullPath threw and pwsh 7's did not (PR-66 head probe).
    if ($Path -match '[\x00-\x1F\x7F-\x9F]') {
        return [pscustomobject]@{ Status = 'Refused'; Path = $null
            Reason = 'The AI model directory path contains a control character; pass a full path such as C:\Program Files\AzureArcFramework\models.' }
    }

    # Resolve once. A relative path joins PowerShell's current FileSystem location, which Start-Process
    # gives the engine as its working directory. A drive-relative path ('C:models') resolves against a
    # different directory in .NET than in Python; a path that starts with a separator is root-relative
    # (the same problem), UNC, '\\?\' or '\\.\'; a ':' after the drive letter names an NTFS stream; and
    # a relative path from a UNC location resolves to a share. Each is refused.
    $resolved = $null
    $plain = $false
    if (-not [string]::IsNullOrWhiteSpace($Path) -and $Path -notmatch '^[\\/]' -and $Path -notmatch '^[A-Za-z]:(?![\\/])') {
        try {
            $location = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
            $resolved = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($location, $Path))
            $plain = $resolved -match '^[A-Za-z]:\\' -and $resolved.IndexOf(':', 2) -lt 0
        }
        catch { $plain = $false }
    }
    if (-not $plain) {
        return [pscustomobject]@{ Status = 'Refused'; Path = $null
            Reason = "AI model directory '$Path' is not a plain local path; pass a full path such as C:\Program Files\AzureArcFramework\models." }
    }

    $readFailure = "The access control list of AI model directory '$resolved' or of an item in it could not be read; the models were not loaded."
    try {
        # A drive letter mapped to a share reports the server's ACL, as a UNC path would, so it is refused
        # (DriveType Network on pwsh 7 and 5.1; a subst drive reports Fixed). A failed lookup lands in the catch.
        if ([System.IO.DriveInfo]::new($resolved.Substring(0, 3)).DriveType -eq [System.IO.DriveType]::Network) {
            return [pscustomobject]@{ Status = 'Refused'; Path = $resolved
                Reason = "AI model directory '$resolved' is on a network drive; keep the models on a local drive." }
        }
        if (-not [System.IO.Directory]::Exists($resolved)) {
            return [pscustomobject]@{ Status = 'Missing'; Path = $resolved; Reason = '' }
        }

        $owners = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464',
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $writers = $owners + 'S-1-3-0'
        # WriteData/CreateFiles, AppendData/CreateDirectories, WriteDAC, WriteOwner, GENERIC_WRITE, GENERIC_ALL.
        # Write, Modify and FullControl all include WriteData.
        $writeMask = 0x2 -bor 0x4 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000

        # A trailing separator is dropped first, so that the parent is the real parent ('C:\' keeps its own).
        $directory = $resolved.TrimEnd('\')
        if ($directory.Length -lt 3) { $directory = $resolved }
        $targets = [System.Collections.Generic.List[object]]::new()
        $targets.Add(@{ Path = $directory; Role = 'directory' })
        $parent = [System.IO.Path]::GetDirectoryName($directory)
        if ($parent) { $targets.Add(@{ Path = $parent; Role = 'parent directory' }) }
        foreach ($entry in [System.IO.Directory]::GetFileSystemEntries($directory, '*.pkl')) {
            $targets.Add(@{ Path = $entry; Role = 'model file' })
        }

        foreach ($target in $targets) {
            if ([System.IO.File]::GetAttributes($target.Path) -band [System.IO.FileAttributes]::ReparsePoint) {
                return [pscustomobject]@{ Status = 'Refused'; Path = $resolved
                    Reason = "AI model $($target.Role) '$($target.Path)' is a junction, symbolic link or other reparse point; keep the models in a plain directory." }
            }
            # An ACL that cannot be read throws here, or leaves $acl empty and GetOwner throws: both reach the catch.
            $acl = Get-Acl -LiteralPath $target.Path -ErrorAction Stop
            $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier])
            if ($null -eq $owner -or $owners -notcontains $owner.Value) {
                return [pscustomobject]@{ Status = 'Refused'; Path = $resolved
                    Reason = "AI model $($target.Role) '$($target.Path)' is not owned by Administrators, SYSTEM, TrustedInstaller or the current user." }
            }
            foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
                if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
                if (([int]$rule.FileSystemRights -band $writeMask) -eq 0) { continue }
                if ($writers -notcontains $rule.IdentityReference.Value) {
                    $reason = "AI model $($target.Role) '$($target.Path)' can be written by $($rule.IdentityReference.Value); only Administrators, SYSTEM, TrustedInstaller and the current user may write it."
                    if ($target.Role -eq 'parent directory') {
                        $reason += ' Keep the models below a folder only administrators can write; a folder directly under a drive root is refused, because the root lets users create folders.'
                    }
                    return [pscustomobject]@{ Status = 'Refused'; Path = $resolved; Reason = $reason }
                }
            }
        }
        return [pscustomobject]@{ Status = 'Trusted'; Path = $resolved; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Status = 'Refused'; Path = $resolved; Reason = $readFailure }
    }
}

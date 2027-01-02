# The AI model directory trust check (AR-63, PR-66). The engine unpickles the model files in its model
# directory, and unpickling runs code, so Get-PredictiveInsights and Start-AIRemediationWorkflow check the
# directory, its parent and each *.pkl entry before the engine starts: the owner must be Administrators,
# SYSTEM, TrustedInstaller or the current user, no other principal (CREATOR OWNER aside) may hold a write
# right, and none may be a junction, symbolic link or other reparse point. The engine is then given the
# full path that was checked.
# Unit rows read ACLs from a mocked Get-Acl built from SDDL (Get-Acl is the only cmdlet the check calls);
# folders, files and junctions are real. A separate Describe runs the check on real ACLs. The call-site
# rows mock Start-PredictiveInsightsProcess (Get-PredictiveInsights) or Start-Process
# (Start-AIRemediationWorkflow), or run a child pwsh whose engine stand-in writes a marker when it starts.

BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\src\Powershell'))
    $script:HelperPath = Join-Path $script:SrcRoot 'utils\Test-ModelDirectoryTrust.ps1'
    $script:Good = 'O:BAD:(A;;FA;;;BA)(A;;FA;;;SY)'
    $script:Me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $script:TrustedInstaller = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'

    # A real interpreter: never a WindowsApps alias (they fail under Start-Process) or a batch shim.
    $script:Python = Get-Command -Name python, python3 -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' -and $_.Extension -eq '.exe' } |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $script:Python) { throw 'Test-ModelDirectoryTrust tests need python.exe on PATH (outside WindowsApps).' }

    function New-TestSecurity {
        param([Parameter(Mandatory)][string]$Sddl, [switch]$File)
        $security = if ($File) { [System.Security.AccessControl.FileSecurity]::new() } else { [System.Security.AccessControl.DirectorySecurity]::new() }
        $security.SetSecurityDescriptorSddlForm($Sddl)
        $security
    }

    # TestDrive\<Name>\models holding the named files; Root is the parent the check reads.
    function New-ModelTree {
        param([Parameter(Mandatory)][string]$Name, [string[]]$Pkl = @('a1.pkl', 'a2.pkl'))
        $root = Join-Path $TestDrive $Name
        $dir = Join-Path $root 'models'
        [void][System.IO.Directory]::CreateDirectory($dir)
        foreach ($leaf in $Pkl) { [System.IO.File]::WriteAllText((Join-Path $dir $leaf), 'not a pickle') }
        [pscustomobject]@{ Root = $root; Dir = $dir; Pkl = @($Pkl | ForEach-Object { Join-Path $dir $_ }) }
    }

    # A real ACE: BUILTIN\Users Modify on a real folder (no mock may be active when this runs).
    function Add-UsersModify {
        param([Parameter(Mandatory)][string]$Path)
        $acl = Microsoft.PowerShell.Security\Get-Acl -LiteralPath $Path
        $users = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($users, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Microsoft.PowerShell.Security\Set-Acl -LiteralPath $Path -AclObject $acl
    }

    # Folders with a real BUILTIN\Users Modify ACE, made before any Describe mocks Get-Acl.
    $script:RealBad = Join-Path $TestDrive 'real-bad\models'
    [void][System.IO.Directory]::CreateDirectory($script:RealBad)
    Add-UsersModify -Path $script:RealBad

    # The engine stand-in for child processes: it appends a line to the marker when it starts.
    $script:Marker = Join-Path $TestDrive 'engine-ran.txt'
    $script:MarkerEngineDir = Join-Path $TestDrive 'marker engine'
    [void][System.IO.Directory]::CreateDirectory($script:MarkerEngineDir)
    $script:MarkerEngine = Join-Path $script:MarkerEngineDir 'invoke_ai_engine.py'
    Set-Content -LiteralPath $script:MarkerEngine -Encoding ascii -Value @(
        'import sys'
        "open(r'$($script:Marker)', 'a').write('ran\n')"
        'sys.stdout.write("{}")'
    )

    # The remediation workflow's engine stand-in (Start-Process is mocked, so it never runs) and its stubs.
    # Made here: each Describe's TestDrive items are removed when it ends.
    $script:SawEngineDir = Join-Path $TestDrive 'saw engine'
    [void][System.IO.Directory]::CreateDirectory($script:SawEngineDir)
    $script:SawEngine = Join-Path $script:SawEngineDir 'invoke_ai_engine.py'
    Set-Content -LiteralPath $script:SawEngine -Value '# not run'
    $script:SawPlaceholder = Join-Path $script:SawEngineDir 'models_placeholder'
    $script:StubDir = Join-Path $TestDrive 'stubs'
    [void][System.IO.Directory]::CreateDirectory($script:StubDir)
    # Stage doubles define the stage's function and nothing else: the workflow loads only such files (PR-50).
    Set-Content -Path (Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1') -Value @'
function ConvertTo-AIFeatures {
    param($InputData, [string]$LogPath, $FeatureDefinition)
    @([PSCustomObject]@{ cpu = 0.4; memory = 0.2; error_count = 0 })
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1') -Value @'
function Get-AIRecommendations {
    param($InputFeatures, [string]$LogPath, $RecommendationRulesPath)
    @()
}
'@
    Set-Content -Path (Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1') -Value @'
function Find-IssuePatterns {
    param($InputData, [string]$LogPath, $IssuePatternDefinitionsPath)
    @([PSCustomObject]@{
        MatchedIssueId          = 'ServiceRestartLoop'
        PatternSeverity         = 'High'
        SuggestedRemediationId  = 'REM_RestartService_Generic'
        MatchedIssueDescription = 'Service restart loop detected'
    })
}
'@
    $script:ActionRan = Join-Path $script:StubDir 'action-ran.txt'
    Set-Content -Path (Join-Path $script:StubDir 'Start-RemediationAction-ok.ps1') -Value @'
function Start-RemediationAction {
    param($ApprovedAction, [string]$LogPath)
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'action-ran.txt') -Value 'ran'
    [PSCustomObject]@{ RemediationActionId = $ApprovedAction.RemediationActionId; Status = 'Success'; Output = 'ok'; Errors = '' }
}
'@
}

Describe 'Test-ModelDirectoryTrust' {
    BeforeAll {
        . $script:HelperPath
        # Get-Acl returns the SDDL mapped to the path, else the good default; a path in AclThrow throws,
        # a path in AclNothing writes an error and returns nothing, a path in AclSilent returns nothing.
        Mock Get-Acl {
            $key = [string]@($LiteralPath)[0]
            if ($script:AclThrow -contains $key) { throw 'pr66 acl boom' }
            if ($script:AclNothing -contains $key) { Write-Error 'pr66 acl unreadable'; return }
            if ($script:AclSilent -contains $key) { return }
            $sddl = $script:AclMap[$key]
            if (-not $sddl) { $sddl = $script:Good }
            New-TestSecurity -Sddl $sddl -File:([System.IO.File]::Exists($key))
        }
    }
    BeforeEach {
        $script:AclMap = @{}
        $script:AclThrow = @()
        $script:AclNothing = @()
        $script:AclSilent = @()
    }

    Context 'accepts' {
        It 'trusts a directory, its parent and two model files that only Administrators and SYSTEM can write' {
            $t = New-ModelTree -Name 'a1'
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Trusted'
            $v.Path | Should -BeExactly $t.Dir
            Should -Invoke Get-Acl -Times 4 -Exactly
            Should -Invoke Get-Acl -Times 1 -Exactly -ParameterFilter { [string]@($LiteralPath)[0] -ceq $t.Root }
        }

        It 'trusts <Who> as owner and writer of every checked item' -ForEach @(
            @{ Who = 'SYSTEM'; Sid = 'S-1-5-18' }
            @{ Who = 'TrustedInstaller'; Sid = 'TI' }
            @{ Who = 'the current user'; Sid = 'ME' }
            @{ Who = 'Administrators'; Sid = 'S-1-5-32-544' }
        ) {
            $principal = switch ($Sid) { 'TI' { $script:TrustedInstaller } 'ME' { $script:Me } default { $Sid } }
            $t = New-ModelTree -Name "a2-$Who"
            foreach ($path in @($t.Dir, $t.Root) + $t.Pkl) { $script:AclMap[$path] = "O:${principal}D:(A;;FA;;;$principal)" }
            (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Trusted'
            Should -Invoke Get-Acl -Times 4 -Exactly
        }

        It 'trusts <Case> on the directory' -ForEach @(
            @{ Case = 'CREATOR OWNER full control for new items'; Ace = '(A;OICIIO;GA;;;CO)' }
            @{ Case = 'Users read and execute, also for new items'; Ace = '(A;;0x1200a9;;;BU)(A;OICIIO;0xa0000000;;;BU)' }
            @{ Case = 'a Deny of write to Users'; Ace = '(D;;0x2;;;BU)' }
        ) {
            $t = New-ModelTree -Name ('a3-' + $Case.Length)
            $script:AclMap[$t.Dir] = $script:Good + $Ace
            (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Trusted'
            Should -Invoke Get-Acl -Times 4 -Exactly
        }

        It 'trusts a directory whose ACL is empty (only its allowlisted owner can change it)' {
            $t = New-ModelTree -Name 'a4'
            $script:AclMap[$t.Dir] = 'O:BAD:'
            (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Trusted'
            Should -Invoke Get-Acl -Times 4 -Exactly
        }

        It 'trusts a directory with no model file after reading the directory and its parent' {
            $t = New-ModelTree -Name 'a5' -Pkl @()
            (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Trusted'
            Should -Invoke Get-Acl -Times 2 -Exactly
        }

        It 'checks a drive root on its own, with no parent' {
            $root = (Split-Path -Path $TestDrive -Qualifier) + '\'
            $pkl = @([System.IO.Directory]::GetFileSystemEntries($root, '*.pkl')).Count
            $v = Test-ModelDirectoryTrust -Path $root
            $v.Status | Should -BeExactly 'Trusted'
            Should -Invoke Get-Acl -Times (1 + $pkl) -Exactly
            Should -Invoke Get-Acl -Times 1 -Exactly -ParameterFilter { [string]@($LiteralPath)[0] -ceq $root }
        }

        It 'checks a folder whose name holds wildcard characters by its literal path' {
            $t = New-ModelTree -Name 'a6' -Pkl @('h.pkl')
            $bracket = Join-Path $t.Root 'mod[1]'
            [System.IO.Directory]::Move($t.Dir, $bracket)
            $v = Test-ModelDirectoryTrust -Path $bracket
            $v.Status | Should -BeExactly 'Trusted'
            $v.Path | Should -BeExactly $bracket
            Should -Invoke Get-Acl -Times 3 -Exactly
            Should -Invoke Get-Acl -Times 1 -Exactly -ParameterFilter { [string]@($LiteralPath)[0] -ceq $bracket }
        }
    }

    Context 'refuses an owner outside the allowlist' {
        It 'refuses when the <Item> is owned by Users' -ForEach @(
            @{ Item = 'directory'; Reads = 1 }
            @{ Item = 'parent directory'; Reads = 2 }
            @{ Item = 'last model file'; Reads = 4 }
        ) {
            $t = New-ModelTree -Name ('r1-' + $Reads)
            $target = switch ($Item) { 'directory' { $t.Dir } 'parent directory' { $t.Root } default { $t.Pkl[-1] } }
            @([System.IO.Directory]::GetFileSystemEntries($t.Dir, '*.pkl'))[-1] | Should -BeExactly $t.Pkl[-1]
            $script:AclMap[$target] = 'O:BUD:(A;;FA;;;BA)'
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*'$target'*not owned by*"
            Should -Invoke Get-Acl -Times $Reads -Exactly
        }

        It 'refuses an item whose owner cannot be read' {
            $t = New-ModelTree -Name 'r1b'
            $script:AclMap[$t.Dir] = 'D:(A;;FA;;;BA)'
            (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Refused'
            Should -Invoke Get-Acl -Times 1 -Exactly
        }
    }

    Context 'refuses a write right for a principal outside the allowlist' {
        It 'refuses Users holding <Right> on the directory' -ForEach @(
            @{ Right = 'WriteData'; Mask = '0x2' }
            @{ Right = 'AppendData'; Mask = '0x4' }
            @{ Right = 'ChangePermissions'; Mask = 'WD' }
            @{ Right = 'TakeOwnership'; Mask = 'WO' }
            @{ Right = 'GENERIC_WRITE'; Mask = 'GW' }
            @{ Right = 'GENERIC_ALL'; Mask = 'GA' }
        ) {
            $t = New-ModelTree -Name ('r2-' + $Right)
            $script:AclMap[$t.Dir] = $script:Good + "(A;;$Mask;;;BU)"
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*'$($t.Dir)' can be written by S-1-5-32-545*"
            Should -Invoke Get-Acl -Times 1 -Exactly
        }

        It 'refuses Modify for <Who>, a principal no denylist would name' -ForEach @(
            @{ Who = 'a domain group (RID 513)'; Sid = 'S-1-5-21-1-2-3-513' }
            @{ Who = 'a domain account'; Sid = 'S-1-5-21-1-2-3-1234' }
            @{ Who = 'a service SID other than TrustedInstaller'; Sid = 'S-1-5-80-1-2-3-4-5' }
        ) {
            $t = New-ModelTree -Name ('r3-' + $Sid)
            $script:AclMap[$t.Dir] = $script:Good + "(A;;0x1301bf;;;$Sid)"
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*can be written by $Sid*"
            Should -Invoke Get-Acl -Times 1 -Exactly
        }

        It 'refuses <Case>' -ForEach @(
            @{ Case = 'a write right Users hold for new items only'; Target = 'directory'; Ace = '(A;OICIIO;GW;;;BU)'; Reads = 1 }
            @{ Case = 'Modify that Users inherit on the directory'; Target = 'directory'; Ace = '(A;ID;0x1301bf;;;BU)'; Reads = 1 }
            @{ Case = 'Modify that Users inherit on the last model file'; Target = 'last'; Ace = '(A;ID;0x1301bf;;;BU)'; Reads = 4 }
            @{ Case = 'Modify for Users on the parent'; Target = 'parent'; Ace = '(A;;0x1301bf;;;BU)'; Reads = 2 }
            @{ Case = 'Modify for Users on the last model file'; Target = 'last'; Ace = '(A;;0x1301bf;;;BU)'; Reads = 4 }
            @{ Case = 'a conditional (callback) write ACE for Users'; Target = 'directory'; Ace = '(XA;;0x1301bf;;;BU;(Member_of {SID(BA)}))'; Reads = 1 }
        ) {
            $t = New-ModelTree -Name ('r4-' + $Case.Length + $Target)
            $path = switch ($Target) { 'directory' { $t.Dir } 'parent' { $t.Root } default { $t.Pkl[-1] } }
            @([System.IO.Directory]::GetFileSystemEntries($t.Dir, '*.pkl'))[-1] | Should -BeExactly $t.Pkl[-1]
            $script:AclMap[$path] = $script:Good + $Ace
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*'$path' can be written by S-1-5-32-545*"
            Should -Invoke Get-Acl -Times $Reads -Exactly
        }

        It 'refuses a directory with no access control list (everyone has full control)' {
            $t = New-ModelTree -Name 'r5'
            $script:AclMap[$t.Dir] = 'O:BAD:NO_ACCESS_CONTROL'
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike '*can be written by S-1-1-0*'
            Should -Invoke Get-Acl -Times 1 -Exactly
        }

        It 'refuses a parent that lets users create folders, as a drive root does, and says to move the models' {
            $t = New-ModelTree -Name 'r6'
            $script:AclMap[$t.Root] = $script:Good + '(A;;0x4;;;AU)'
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*parent directory '$($t.Root)' can be written by S-1-5-11*directly under a drive root*"
            Should -Invoke Get-Acl -Times 2 -Exactly
        }

        It 'checks the real parent of a path given with a trailing <Case>' -ForEach @(
            @{ Case = 'backslash'; Tail = '\' }
            @{ Case = 'slash'; Tail = '/' }
        ) {
            $t = New-ModelTree -Name ('r7-' + $Case)
            $script:AclMap[$t.Root] = $script:Good + '(A;;0x1301bf;;;BU)'
            $v = Test-ModelDirectoryTrust -Path ($t.Dir + $Tail)
            $v.Status | Should -BeExactly 'Refused'
            Should -Invoke Get-Acl -Times 1 -Exactly -ParameterFilter { [string]@($LiteralPath)[0] -ceq $t.Root }
            Should -Invoke Get-Acl -Times 2 -Exactly
        }

        It 'refuses a model file with Users Modify in a folder whose name holds wildcard characters' {
            $t = New-ModelTree -Name 'r8' -Pkl @('h.pkl')
            $bracket = Join-Path $t.Root 'mod[1]'
            [System.IO.Directory]::Move($t.Dir, $bracket)
            $script:AclMap[(Join-Path $bracket 'h.pkl')] = $script:Good + '(A;;0x1301bf;;;BU)'
            (Test-ModelDirectoryTrust -Path $bracket).Status | Should -BeExactly 'Refused'
            Should -Invoke Get-Acl -Times 3 -Exactly
        }
    }

    Context 'refuses reparse points' {
        # Each junction is removed (the link only, not its target) when its It ends, so that no link
        # is left for TestDrive's recursive cleanup.
        BeforeEach { $script:Junction = $null }
        AfterEach { if ($script:Junction -and [System.IO.Directory]::Exists($script:Junction)) { [System.IO.Directory]::Delete($script:Junction, $false) } }

        It 'refuses a directory that is a junction, before reading any ACL' {
            $t = New-ModelTree -Name 'r9'
            $script:Junction = Join-Path $t.Root 'models-junction'
            New-Item -ItemType Junction -Path $script:Junction -Target $t.Dir | Out-Null
            $v = Test-ModelDirectoryTrust -Path $script:Junction
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*directory '$($script:Junction)' is a junction, symbolic link or other reparse point*"
            Should -Invoke Get-Acl -Times 0 -Exactly
        }

        It 'refuses a parent that is a junction' {
            $t = New-ModelTree -Name 'r10'
            $script:Junction = Join-Path $TestDrive 'r10-junction'
            New-Item -ItemType Junction -Path $script:Junction -Target $t.Root | Out-Null
            $v = Test-ModelDirectoryTrust -Path (Join-Path $script:Junction 'models')
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*parent directory '$($script:Junction)' is a junction*"
            Should -Invoke Get-Acl -Times 1 -Exactly
        }

        It 'refuses a *.pkl entry that is a junction, listed after a plain model file' {
            $t = New-ModelTree -Name 'r11' -Pkl @('a1.pkl')
            $target = Join-Path $TestDrive 'r11-target'
            [void][System.IO.Directory]::CreateDirectory($target)
            $script:Junction = Join-Path $t.Dir 'z.pkl'
            New-Item -ItemType Junction -Path $script:Junction -Target $target | Out-Null
            @([System.IO.Directory]::GetFileSystemEntries($t.Dir, '*.pkl'))[-1] | Should -BeExactly $script:Junction
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*model file '$($script:Junction)' is a junction*"
            Should -Invoke Get-Acl -Times 3 -Exactly
        }

        It 'refuses a junction whose name holds wildcard characters' {
            $t = New-ModelTree -Name 'r12'
            $script:Junction = Join-Path $t.Root 'mod[1]'
            New-Item -ItemType Junction -Path $script:Junction -Target $t.Dir | Out-Null
            (Test-ModelDirectoryTrust -Path $script:Junction).Status | Should -BeExactly 'Refused'
            Should -Invoke Get-Acl -Times 0 -Exactly
        }
    }

    Context 'refuses when an ACL cannot be read' {
        It 'refuses when Get-Acl throws for the <Item>, without its message' -ForEach @(
            @{ Item = 'directory'; Reads = 1 }
            @{ Item = 'parent directory'; Reads = 2 }
            @{ Item = 'last model file'; Reads = 4 }
        ) {
            $t = New-ModelTree -Name ('r13-' + $Reads)
            $target = switch ($Item) { 'directory' { $t.Dir } 'parent directory' { $t.Root } default { $t.Pkl[-1] } }
            $script:AclThrow = @($target)
            $v = Test-ModelDirectoryTrust -Path $t.Dir
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike '*could not be read*'
            $v.Reason | Should -Not -BeLike '*pr66 acl boom*'
            Should -Invoke Get-Acl -Times $Reads -Exactly
        }

        It 'refuses when Get-Acl returns nothing<Note>' -ForEach @(
            @{ Note = ''; Preference = 'Continue'; Silent = $false }
            @{ Note = ' under $ErrorActionPreference SilentlyContinue'; Preference = 'SilentlyContinue'; Silent = $false }
            @{ Note = ' and writes no error'; Preference = 'Continue'; Silent = $true }
        ) {
            $t = New-ModelTree -Name ('r14-' + $Preference + $Silent)
            if ($Silent) { $script:AclSilent = @($t.Dir) } else { $script:AclNothing = @($t.Dir) }
            $saved = $ErrorActionPreference
            try {
                $ErrorActionPreference = $Preference
                $v = Test-ModelDirectoryTrust -Path $t.Dir -ErrorAction SilentlyContinue
            }
            finally { $ErrorActionPreference = $saved }
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike "*'$($t.Dir)'*could not be read*"
            Should -Invoke Get-Acl -Times 1 -Exactly
        }
    }

    Context 'resolves the path once' {
        It 'resolves a relative path against the current FileSystem location, from <Case>' -ForEach @(
            @{ Case = 'the TestDrive: drive'; Location = 'TestDrive:\' }
            @{ Case = 'a registry location'; Location = 'HKCU:\' }
        ) {
            $t = New-ModelTree -Name ('r15-' + $Location.Length)
            $relative = (Split-Path -Leaf $t.Root) + '\models'
            Push-Location -LiteralPath $TestDrive
            try {
                Push-Location -Path $Location
                try { $v = Test-ModelDirectoryTrust -Path $relative }
                finally { Pop-Location }
            }
            finally { Pop-Location }
            $v.Status | Should -BeExactly 'Trusted'
            $v.Path | Should -BeExactly ([System.IO.Path]::GetFullPath($t.Dir))
            Should -Invoke Get-Acl -Times 4 -Exactly
        }

        It 'refuses a relative path when the current location is a UNC share' {
            $t = New-ModelTree -Name 'r16-unc-location'
            $drive = Split-Path -Path $t.Root -Qualifier
            $share = '\\localhost\' + $drive.Substring(0, 1) + '$' + $t.Root.Substring(2)
            Test-Path -LiteralPath $share -PathType Container | Should -BeTrue -Because 'the row needs the admin share of the TestDrive volume'
            Push-Location -LiteralPath $share
            try { $v = Test-ModelDirectoryTrust -Path 'models' }
            finally { Pop-Location }
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike '*is not a plain local path*'
            Should -Invoke Get-Acl -Times 0 -Exactly
        }

        It 'refuses a directory on a drive letter mapped to a network share' {
            $t = New-ModelTree -Name 'r16-mapped'
            $drive = Split-Path -Path $t.Root -Qualifier
            $share = '\\localhost\' + $drive.Substring(0, 1) + '$' + $t.Root.Substring(2)
            $used = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
            $letter = @(90..68 | ForEach-Object { [string][char]$_ } | Where-Object { $used -notcontains $_ })[0]
            $null = & net.exe use "${letter}:" $share /persistent:no
            try {
                [System.IO.DriveInfo]::new("${letter}:\").DriveType | Should -Be ([System.IO.DriveType]::Network) -Because 'the row needs a mapped network drive'
                [System.IO.Directory]::Exists("${letter}:\models") | Should -BeTrue
                $v = Test-ModelDirectoryTrust -Path "${letter}:\models"
            }
            finally { $null = & net.exe use "${letter}:" /delete /y }
            $v.Status | Should -BeExactly 'Refused'
            $v.Reason | Should -BeLike '*is on a network drive*'
            Should -Invoke Get-Acl -Times 0 -Exactly
        }

        It 'refuses <Case> before reading anything' -ForEach @(
            @{ Case = 'a drive-relative path'; Form = 'drive-relative' }
            @{ Case = 'a root-relative path'; Form = 'root-relative' }
            @{ Case = 'an NTFS stream name'; Form = 'stream' }
            @{ Case = 'a \\?\ path'; Form = 'extended' }
            @{ Case = 'a \\.\ path'; Form = 'device' }
            @{ Case = 'a UNC path to an admin share'; Form = 'unc' }
            @{ Case = 'a UNC path with forward slashes'; Form = 'unc-slash' }
            @{ Case = 'an empty path'; Form = 'empty' }
            @{ Case = 'a path of spaces'; Form = 'spaces' }
        ) {
            $t = New-ModelTree -Name ('r16-' + $Form)
            $drive = Split-Path -Path $t.Dir -Qualifier
            $given = switch ($Form) {
                'drive-relative' { $drive + 'models' }
                'root-relative' { $t.Dir.Substring(2) }
                'stream' { $t.Dir + '::$INDEX_ALLOCATION' }
                'extended' { '\\?\' + $t.Dir }
                'device' { '\\.\' + $t.Dir }
                'unc' { '\\localhost\' + $drive.Substring(0, 1) + '$' + $t.Dir.Substring(2) }
                'unc-slash' { '//server/share/models' }
                'empty' { '' }
                'spaces' { '   ' }
            }
            $v = Test-ModelDirectoryTrust -Path $given
            $v.Status | Should -BeExactly 'Refused'
            $v.Path | Should -BeNullOrEmpty
            $v.Reason | Should -BeLike '*is not a plain local path*'
            Should -Invoke Get-Acl -Times 0 -Exactly
        }
    }

    Context 'refuses control characters' {
        It 'refuses a path holding <Case> without echoing it' -ForEach @(
            @{ Case = 'NUL'; Code = 0x00 }
            @{ Case = 'TAB'; Code = 0x09 }
            @{ Case = 'LF'; Code = 0x0A }
            @{ Case = 'U+001F'; Code = 0x1F }
            @{ Case = 'DEL'; Code = 0x7F }
            @{ Case = 'U+0085'; Code = 0x85 }
            @{ Case = 'U+009F'; Code = 0x9F }
        ) {
            # Booleans only: a failure message that quoted the path or reason would carry the control
            # character, which the result XML writer refuses (PR-117, PR-66 record@dbe89d8).
            $t = New-ModelTree -Name ('r19-' + $Code)
            $control = [string][char]$Code
            $v = Test-ModelDirectoryTrust -Path ($t.Dir + $control)
            [string]::Equals([string]$v.Status, 'Refused', [System.StringComparison]::Ordinal) | Should -BeTrue
            [string]::IsNullOrEmpty([string]$v.Path) | Should -BeTrue
            ([string]$v.Reason -like '*contains a control character*') | Should -BeTrue
            ([string]$v.Reason).Contains($control) | Should -BeFalse
            Should -Invoke Get-Acl -Times 0 -Exactly
        }

        It 'does not refuse U+00A0 at the end of a path (not a control character)' {
            $t = New-ModelTree -Name 'r20'
            (Test-ModelDirectoryTrust -Path ($t.Dir + [string][char]0xA0)).Status | Should -Not -BeExactly 'Refused'
        }
    }

    Context 'reports a missing directory' {
        It 'reports <Case> as Missing with its full path and reads no ACL' -ForEach @(
            @{ Case = 'a path that does not exist'; IsFile = $false }
            @{ Case = 'a path that names a file'; IsFile = $true }
        ) {
            $t = New-ModelTree -Name ('r17-' + $IsFile)
            $path = if ($IsFile) { $t.Pkl[0] } else { Join-Path $t.Root 'absent' }
            $v = Test-ModelDirectoryTrust -Path $path
            $v.Status | Should -BeExactly 'Missing'
            $v.Path | Should -BeExactly $path
            Should -Invoke Get-Acl -Times 0 -Exactly
        }
    }

    It 'checks on Windows (never NotChecked here)' {
        [System.Environment]::OSVersion.Platform | Should -Be ([System.PlatformID]::Win32NT)
        $t = New-ModelTree -Name 'r18'
        $script:AclMap[$t.Dir] = 'O:BUD:(A;;FA;;;BA)'
        (Test-ModelDirectoryTrust -Path $t.Dir).Status | Should -BeExactly 'Refused'
    }
}

Describe 'Test-ModelDirectoryTrust on real ACLs' {
    BeforeAll { . $script:HelperPath }

    It 'refuses a real directory that grants Users Modify' {
        $v = Test-ModelDirectoryTrust -Path $script:RealBad
        $v.Status | Should -BeExactly 'Refused'
        $v.Reason | Should -BeLike "*'$($script:RealBad)' can be written by S-1-5-32-545*"
    }

    It 'trusts a directory inside a folder only the current user, SYSTEM and Administrators can write' {
        # The real-engine rows build their model directory the same way (CI's sandbox TEMP grants Users write).
        . (Join-Path $PSScriptRoot '..\_support\New-TrustedModelDirectory.ps1')
        $dir = New-TrustedModelDirectory -Container (Join-Path $TestDrive 'real-hardened')
        [System.IO.File]::WriteAllText((Join-Path $dir 'h.pkl'), 'x')
        $v = Test-ModelDirectoryTrust -Path $dir
        $v.Status | Should -BeExactly 'Trusted' -Because $v.Reason
    }

    It 'refuses a directory whose model files cannot be listed' {
        $dir = Join-Path $TestDrive 'real-nolist\models'
        [void][System.IO.Directory]::CreateDirectory($dir)
        [System.IO.File]::WriteAllText((Join-Path $dir 'h.pkl'), 'x')
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $deny = [System.Security.AccessControl.FileSystemAccessRule]::new($me, 'ListDirectory', 'None', 'None', 'Deny')
        $acl = Get-Acl -LiteralPath $dir
        $acl.AddAccessRule($deny)
        Set-Acl -LiteralPath $dir -AclObject $acl
        try {
            $v = Test-ModelDirectoryTrust -Path $dir
        }
        finally {
            $acl = Get-Acl -LiteralPath $dir
            [void]$acl.RemoveAccessRule($deny)
            Set-Acl -LiteralPath $dir -AclObject $acl
        }
        $v.Status | Should -BeExactly 'Refused'
        $v.Reason | Should -BeLike '*could not be read*'
    }
}

Describe 'Get-PredictiveInsights: model directory trust' {
    BeforeAll {
        Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force
        $script:EngineDir = Join-Path $TestDrive 'gpi engine'
        [void][System.IO.Directory]::CreateDirectory($script:EngineDir)
        $script:Engine = Join-Path $script:EngineDir 'invoke_ai_engine.py'
        Set-Content -LiteralPath $script:Engine -Value '# not run'
        $script:Placeholder = Join-Path $script:EngineDir 'models_placeholder'
    }
    BeforeEach {
        $script:AclMap = @{}
        $script:Shape = ''
        if ([System.IO.Directory]::Exists($script:Placeholder)) { [System.IO.Directory]::Delete($script:Placeholder, $true) }
        Mock python -ModuleName $script:ModuleName { }
        Mock python3 -ModuleName $script:ModuleName { }
        Mock Write-Log -ModuleName $script:ModuleName { }
        Mock Get-Acl -ModuleName $script:ModuleName {
            $key = [string]@($LiteralPath)[0]
            $sddl = $script:AclMap[$key]
            if (-not $sddl) { $sddl = $script:Good }
            New-TestSecurity -Sddl $sddl -File:([System.IO.File]::Exists($key))
        }
        Mock Start-PredictiveInsightsProcess -ModuleName $script:ModuleName {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{"sentinel":"engine-ran"}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            $process = [pscustomobject]@{ ExitCode = 0 }
            $process | Add-Member -MemberType ScriptMethod -Name 'WaitForExit' -Value { param($ms) $true }
            $process | Add-Member -MemberType ScriptMethod -Name 'Kill' -Value { }
            $process
        }
        $script:Call = @{ ServerName = 'SRV-TRUST'; ScriptPath = $script:Engine; TimeoutSeconds = 10; MaxRetries = 0; CorrelationId = 'cid-trust' }
    }

    It 'refuses a model directory owned by Users before the engine starts, and logs the refusal' {
        $t = New-ModelTree -Name 'g1'
        $script:AclMap[$t.Dir] = 'O:BUD:(A;;FA;;;BA)'
        { Get-PredictiveInsights @script:Call -AIModelDirectory $t.Dir } | Should -Throw "*AI model directory refused:*'$($t.Dir)'*not owned by*"
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
        Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -ceq 'Error' -and $Message -like '*AI model directory refused*' }
    }

    It 'passes a trusted directory given as a relative path to the engine as its full path' {
        $t = New-ModelTree -Name 'g2'
        Push-Location -LiteralPath $TestDrive
        try { $null = Get-PredictiveInsights @script:Call -AIModelDirectory 'g2\models' }
        finally { Pop-Location }
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -clike "* `"--modeldir`" `"$($t.Dir)`" *"
        }
    }

    It 'refuses <Case> returned by the check' -ForEach @(
        @{ Case = 'no result'; Shape = 'null' }
        @{ Case = 'a hashtable'; Shape = 'hashtable' }
        @{ Case = 'the string Trusted'; Shape = 'string' }
        @{ Case = 'two results'; Shape = 'array' }
        @{ Case = 'an unknown status'; Shape = 'unknown' }
        @{ Case = 'a status in lower case'; Shape = 'lower' }
        @{ Case = 'Trusted with an empty path'; Shape = 'empty-path' }
        @{ Case = 'Trusted with no path'; Shape = 'null-path' }
        @{ Case = 'an object with no status'; Shape = 'no-status' }
        @{ Case = 'Refused'; Shape = 'refused' }
    ) {
        $script:Shape = $Shape
        Mock Test-ModelDirectoryTrust -ModuleName $script:ModuleName {
            switch ($script:Shape) {
                'null' { return $null }
                'hashtable' { return @{ Status = 'Trusted'; Path = $Path; Reason = '' } }
                'string' { return 'Trusted' }
                'array' { return @([pscustomobject]@{ Status = 'Trusted'; Path = $Path; Reason = '' }, [pscustomobject]@{ Status = 'Trusted'; Path = $Path; Reason = '' }) }
                'unknown' { return [pscustomobject]@{ Status = 'Unknown'; Path = $Path; Reason = '' } }
                'lower' { return [pscustomobject]@{ Status = 'trusted'; Path = $Path; Reason = '' } }
                'empty-path' { return [pscustomobject]@{ Status = 'Trusted'; Path = ''; Reason = '' } }
                'null-path' { return [pscustomobject]@{ Status = 'Trusted'; Path = $null; Reason = '' } }
                'no-status' { return [pscustomobject]@{ Path = $Path } }
                'refused' { return [pscustomobject]@{ Status = 'Refused'; Path = $Path; Reason = 'pr66 refused' } }
            }
        }
        { Get-PredictiveInsights @script:Call -AIModelDirectory (Join-Path $TestDrive 'g3') } | Should -Throw '*AI model directory refused:*'
        Should -Invoke Test-ModelDirectoryTrust -ModuleName $script:ModuleName -Times 1 -Exactly
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'passes the given path unchanged when the check reports NotChecked' {
        Mock Test-ModelDirectoryTrust -ModuleName $script:ModuleName { [pscustomobject]@{ Status = 'NotChecked'; Path = $Path; Reason = '' } }
        $null = Get-PredictiveInsights @script:Call -AIModelDirectory 'rel\models'
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -clike '* "--modeldir" "rel\models" *'
        }
    }

    It 'refuses the default model directory beside the engine when Users own it' {
        [void][System.IO.Directory]::CreateDirectory($script:Placeholder)
        $script:AclMap[$script:Placeholder] = 'O:BUD:(A;;FA;;;BA)'
        { Get-PredictiveInsights @script:Call } | Should -Throw "*AI model directory refused:*'$($script:Placeholder)'*"
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 0 -Exactly
    }

    It 'passes a trusted default model directory to the engine as its full path' {
        [void][System.IO.Directory]::CreateDirectory($script:Placeholder)
        $null = Get-PredictiveInsights @script:Call
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -clike "* `"--modeldir`" `"$($script:Placeholder)`" *"
        }
    }

    It 'passes no --modeldir when the default model directory is missing (<Case>)' -ForEach @(
        @{ Case = 'no -AIModelDirectory'; Given = $null }
        @{ Case = 'an -AIModelDirectory of spaces'; Given = '   ' }
    ) {
        $extra = @{}
        if ($null -ne $Given) { $extra.AIModelDirectory = $Given }
        $null = Get-PredictiveInsights @script:Call @extra
        Should -Invoke Start-PredictiveInsightsProcess -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -cnotlike '*--modeldir*'
        }
    }
}

Describe 'Get-PredictiveInsights: a silenced refusal still starts no engine' {
    BeforeAll {
        $script:ChildScript = Join-Path $TestDrive 'gpi-child.ps1'
        Set-Content -LiteralPath $script:ChildScript -Encoding ascii -Value @'
param([string]$Mode, [string]$SrcRoot, [string]$Engine, [string]$ModelDir)
$call = @{ ServerName = 'SRV-CHILD'; ScriptPath = $Engine; AIModelDirectory = $ModelDir; TimeoutSeconds = 60; MaxRetries = 0 }
switch ($Mode) {
    'control' {
        Import-Module (Join-Path $SrcRoot 'AzureArcFramework.psd1') -Force
        $null = Get-PredictiveInsights @call
    }
    'erroraction' {
        Import-Module (Join-Path $SrcRoot 'AzureArcFramework.psd1') -Force
        $null = Get-PredictiveInsights @call -ErrorAction SilentlyContinue
    }
    'preference' {
        Import-Module (Join-Path $SrcRoot 'AzureArcFramework.psd1') -Force
        # A module function reads the global preference, not this script's.
        $global:ErrorActionPreference = 'SilentlyContinue'
        $null = Get-PredictiveInsights @call
    }
    'no-helper' {
        # Dot-sourced without the model-directory helper; the caller holds a Trusted-looking variable
        # of the name the function uses.
        . (Join-Path $SrcRoot 'utils\ConvertTo-NativeArgumentString.ps1')
        . (Join-Path $SrcRoot 'utils\Resolve-NativeExecutable.ps1')
        . (Join-Path $SrcRoot 'AI\Get-PredictiveInsights.ps1')
        $modelDirectoryTrust = [pscustomobject]@{ Status = 'Trusted'; Path = $ModelDir; Reason = '' }
        $global:ErrorActionPreference = 'SilentlyContinue'
        $null = Get-PredictiveInsights @call
    }
}
'child-done'
'@
        # Not Get-Process: a global Get-Process stub from another file can shadow it in the full suite.
        $script:Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName

        function Invoke-Child {
            param([string]$Mode, [string]$ModelDir)
            Remove-Item -LiteralPath $script:Marker -ErrorAction SilentlyContinue
            $output = & $script:Pwsh -NoProfile -NonInteractive -File $script:ChildScript -Mode $Mode -SrcRoot $script:SrcRoot `
                -Engine $script:MarkerEngine -ModelDir $ModelDir 2>&1
            [pscustomobject]@{ Done = @($output | Where-Object { "$_" -ceq 'child-done' }).Count; Ran = Test-Path -LiteralPath $script:Marker }
        }
    }

    It 'starts the engine for a missing model directory (the control the refusal rows compare with)' {
        Test-Path -LiteralPath $script:Pwsh -PathType Leaf | Should -BeTrue
        $run = Invoke-Child -Mode 'control' -ModelDir (Join-Path $TestDrive 'child-absent')
        $run.Done | Should -Be 1
        $run.Ran | Should -BeTrue
    }

    It 'starts no engine for a Users-writable directory under <Case>' -ForEach @(
        @{ Case = '-ErrorAction SilentlyContinue'; Mode = 'erroraction' }
        @{ Case = '$ErrorActionPreference SilentlyContinue'; Mode = 'preference' }
        @{ Case = '$ErrorActionPreference SilentlyContinue with the helper not loaded'; Mode = 'no-helper' }
    ) {
        $run = Invoke-Child -Mode $Mode -ModelDir $script:RealBad
        $run.Done | Should -Be 1
        $run.Ran | Should -BeFalse
    }
}

Describe 'Start-AIRemediationWorkflow: model directory trust' {
    BeforeAll {
        # The workflow must load the helper itself; nothing in this block defines it.
        Get-Command -Name Test-ModelDirectoryTrust -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        . (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1')

        function Invoke-TrustWorkflow {
            param([hashtable]$Extra = @{})
            $log = Join-Path $TestDrive ("trust-{0}.log" -f [guid]::NewGuid().ToString('N'))
            $parameters = @{
                InputData                  = @([PSCustomObject]@{ ServerName = 'INPUT-SRV'; cpu_usage = 0.7 })
                RemediationMode            = 'Automatic'
                ServerName                 = 'TRUST-SRV'
                ConvertToAIFeaturesPath    = Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1'
                GetAIRecommendationsPath   = Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1'
                FindIssuePatternsPath      = Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1'
                GetRemediationActionPath   = Join-Path $script:StubDir 'Get-RemediationAction-missing.ps1'
                StartRemediationActionPath = Join-Path $script:StubDir 'Start-RemediationAction-ok.ps1'
                AIEngineScriptPath         = $script:SawEngine
                PythonExecutable           = $script:Python
                EnableRemediationTelemetry = $true
                LogPath                    = $log
            }
            foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
            $result = Start-AIRemediationWorkflow @parameters
            $lines = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log })
            [pscustomobject]@{ Result = $result; Log = $lines; Skipped = @($lines | Where-Object { $_.Contains('Remediation telemetry skipped;') }) }
        }
    }

    BeforeEach {
        $script:AclMap = @{}
        Remove-Item -LiteralPath $script:ActionRan -ErrorAction SilentlyContinue
        if ([System.IO.Directory]::Exists($script:SawPlaceholder)) { [System.IO.Directory]::Delete($script:SawPlaceholder, $true) }
        Mock Get-Acl {
            $key = [string]@($LiteralPath)[0]
            $sddl = $script:AclMap[$key]
            if (-not $sddl) { $sddl = $script:Good }
            New-TestSecurity -Sddl $sddl -File:([System.IO.File]::Exists($key))
        }
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
    }

    It 'skips telemetry with one warning for a model directory owned by Users<Note>, and still runs the action' -ForEach @(
        @{ Note = ''; Preference = 'Continue' }
        @{ Note = ' under $ErrorActionPreference SilentlyContinue'; Preference = 'SilentlyContinue' }
    ) {
        $t = New-ModelTree -Name ('w1-' + $Preference)
        $script:AclMap[$t.Dir] = 'O:BUD:(A;;FA;;;BA)'
        $saved = $ErrorActionPreference
        try {
            $ErrorActionPreference = $Preference
            $run = Invoke-TrustWorkflow -Extra @{ AIModelDirectory = $t.Dir }
        }
        finally { $ErrorActionPreference = $saved }
        @($run.Result.RemediationTelemetryResponses).Count | Should -Be 0
        $run.Skipped.Count | Should -Be 1
        $run.Skipped[0] | Should -BeLike "*[[]WARNING[]]*AI model directory refused:*'$($t.Dir)'*not owned by*"
        Test-Path -LiteralPath $script:ActionRan | Should -BeTrue
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'passes a trusted directory given as a relative path to the engine as its full path' {
        $t = New-ModelTree -Name 'w2'
        Push-Location -LiteralPath $TestDrive
        try { $run = Invoke-TrustWorkflow -Extra @{ AIModelDirectory = 'w2\models' } }
        finally { Pop-Location }
        $run.Skipped.Count | Should -Be 0
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -clike "* `"--modeldir`" `"$($t.Dir)`"*" }
    }

    It 'skips telemetry when the default model directory beside the engine is owned by Users' {
        [void][System.IO.Directory]::CreateDirectory($script:SawPlaceholder)
        $script:AclMap[$script:SawPlaceholder] = 'O:BUD:(A;;FA;;;BA)'
        $run = Invoke-TrustWorkflow
        $run.Skipped.Count | Should -Be 1
        $run.Skipped[0] | Should -BeLike "*'$($script:SawPlaceholder)'*"
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'passes no --modeldir when the default model directory is missing' {
        $run = Invoke-TrustWorkflow -Extra @{ AIModelDirectory = '   ' }
        $run.Skipped.Count | Should -Be 0
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -cnotlike '*--modeldir*' }
    }

    It 'fails the workflow before any action runs when the model-directory helper file is missing' {
        Mock Test-Path { Microsoft.PowerShell.Management\Test-Path @PesterBoundParameters }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*Test-ModelDirectoryTrust.ps1' }
        $run = Invoke-TrustWorkflow
        $run.Result.OverallStatus | Should -BeExactly 'FailedWithError'
        Test-Path -LiteralPath $script:ActionRan | Should -BeFalse
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -like '*Test-ModelDirectoryTrust.ps1' }
    }
}

Describe 'Start-AIRemediationWorkflow: a malformed trust result is a refusal' {
    BeforeAll {
        # A copy of the workflow beside the real argument and executable helpers and a stand-in for the
        # model-directory helper, which returns the shape named in $global:Pr66Shape and counts its calls.
        # The workflow dot-sources its helpers into its own scope, where a Pester mock would not apply.
        $copyRoot = Join-Path $TestDrive 'shape-copy'
        foreach ($folder in 'AI', 'utils') { [void][System.IO.Directory]::CreateDirectory((Join-Path $copyRoot $folder)) }
        Copy-Item -LiteralPath (Join-Path $script:SrcRoot 'AI\Start-AIRemediationWorkflow.ps1') -Destination (Join-Path $copyRoot 'AI')
        foreach ($helper in 'ConvertTo-NativeArgumentString.ps1', 'Resolve-NativeExecutable.ps1') {
            Copy-Item -LiteralPath (Join-Path $script:SrcRoot "utils\$helper") -Destination (Join-Path $copyRoot 'utils')
        }
        Set-Content -LiteralPath (Join-Path $copyRoot 'utils\Test-ModelDirectoryTrust.ps1') -Value @'
function Test-ModelDirectoryTrust {
    param([AllowEmptyString()][string]$Path)
    $global:Pr66ShapeCalls++
    switch ($global:Pr66Shape) {
        'null' { return $null }
        'hashtable' { return @{ Status = 'Trusted'; Path = $Path; Reason = '' } }
        'string' { return 'Trusted' }
        'array' { return @([pscustomobject]@{ Status = 'Trusted'; Path = $Path; Reason = '' }, [pscustomobject]@{ Status = 'Trusted'; Path = $Path; Reason = '' }) }
        'unknown' { return [pscustomobject]@{ Status = 'Unknown'; Path = $Path; Reason = '' } }
        'lower' { return [pscustomobject]@{ Status = 'trusted'; Path = $Path; Reason = '' } }
        'empty-path' { return [pscustomobject]@{ Status = 'Trusted'; Path = ''; Reason = '' } }
        'null-path' { return [pscustomobject]@{ Status = 'Trusted'; Path = $null; Reason = '' } }
        'no-status' { return [pscustomobject]@{ Path = $Path } }
        'refused' { return [pscustomobject]@{ Status = 'Refused'; Path = $Path; Reason = 'pr66 refused' } }
        'notchecked' { return [pscustomobject]@{ Status = 'NotChecked'; Path = $Path; Reason = '' } }
    }
}
'@
        . (Join-Path $copyRoot 'AI\Start-AIRemediationWorkflow.ps1')

        $script:ShapeLog = Join-Path $TestDrive 'shape.log'
        $script:ShapeCall = @{
            InputData                  = @([PSCustomObject]@{ ServerName = 'INPUT-SRV'; cpu_usage = 0.7 })
            RemediationMode            = 'Automatic'
            ServerName                 = 'SHAPE-SRV'
            ConvertToAIFeaturesPath    = Join-Path $script:StubDir 'ConvertTo-AIFeatures-ok.ps1'
            GetAIRecommendationsPath   = Join-Path $script:StubDir 'Get-AIRecommendations-empty.ps1'
            FindIssuePatternsPath      = Join-Path $script:StubDir 'Find-IssuePatterns-one.ps1'
            GetRemediationActionPath   = Join-Path $script:StubDir 'Get-RemediationAction-missing.ps1'
            StartRemediationActionPath = Join-Path $script:StubDir 'Start-RemediationAction-ok.ps1'
            # The copy has no ..\remediation folder; an action runs only when its validation stages load (gate 9).
            GetValidationStepPath      = Join-Path $script:SrcRoot 'remediation\Get-ValidationStep.ps1'
            TestRemediationResultPath  = Join-Path $script:SrcRoot 'remediation\Test-RemediationResult.ps1'
            AIEngineScriptPath         = $script:SawEngine
            PythonExecutable           = $script:Python
            EnableRemediationTelemetry = $true
            AIModelDirectory           = 'rel\models'
            LogPath                    = $script:ShapeLog
        }
    }
    BeforeEach {
        Remove-Item -LiteralPath $script:ShapeLog -ErrorAction SilentlyContinue
        $global:Pr66ShapeCalls = 0
        Mock Start-Process {
            Set-Content -LiteralPath $RedirectStandardOutput -Value '{}'
            Set-Content -LiteralPath $RedirectStandardError -Value ''
            [pscustomobject]@{ ExitCode = 0 }
        }
    }
    AfterAll { Remove-Variable -Name Pr66Shape, Pr66ShapeCalls -Scope Global -ErrorAction SilentlyContinue }

    It 'skips telemetry when the check returns <Case>' -ForEach @(
        @{ Case = 'no result'; Shape = 'null' }
        @{ Case = 'a hashtable'; Shape = 'hashtable' }
        @{ Case = 'the string Trusted'; Shape = 'string' }
        @{ Case = 'two results'; Shape = 'array' }
        @{ Case = 'an unknown status'; Shape = 'unknown' }
        @{ Case = 'a status in lower case'; Shape = 'lower' }
        @{ Case = 'Trusted with an empty path'; Shape = 'empty-path' }
        @{ Case = 'Trusted with no path'; Shape = 'null-path' }
        @{ Case = 'an object with no status'; Shape = 'no-status' }
        @{ Case = 'Refused'; Shape = 'refused' }
    ) {
        $global:Pr66Shape = $Shape
        $null = Start-AIRemediationWorkflow @script:ShapeCall
        $lines = @(Get-Content -LiteralPath $script:ShapeLog)
        @($lines | Where-Object { $_.Contains('Remediation telemetry skipped;') -and $_.Contains('AI model directory refused:') }).Count | Should -Be 1
        $global:Pr66ShapeCalls | Should -Be 1
        Should -Invoke Start-Process -Times 0 -Exactly
    }

    It 'passes the given path unchanged when the check reports NotChecked' {
        $global:Pr66Shape = 'notchecked'
        $null = Start-AIRemediationWorkflow @script:ShapeCall
        $global:Pr66ShapeCalls | Should -Be 1
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter { $ArgumentList -clike '* "--modeldir" "rel\models"*' }
    }
}

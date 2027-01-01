# tests/Powershell/unit/SmallInput.TwoShells.Tests.ps1
#
# Five commands with small, empty or missing input, in Windows PowerShell 5.1 and in
# PowerShell 7: one child process per shell, with the module imported.
#   B rows: Backup-OperationState. P and W rows: Invoke-AIPatternAnalysis.
#   R, L and G rows: Get-RemediationAction. O rows: New-ArcDeployment. A rows: Deploy-ArcAgent.
#   L: which ID of an item counts. Each L item is followed by one with the ID NEXT, so
#   that a lost item shows. G: the parameters of a rule. E: what the executor starts.
#
# The files in remediation\ are loaded in the module's scope, because the module's
# StrictMode applies there. An O or A case whose name ends in "alone" is a plain script
# in a process of its own: a try anywhere around the call hides what is tested. It
# writes 'started' before the call, and its result only when the script goes on.
# With the error action Continue or Stop a throw ends such a script; named=True says that
# the message is on its error stream.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $pair = 'Both ServicePrincipalAppId and ServicePrincipalSecret must be provided for service principal onboarding.'
    $quote = 'ResourceGroupName contains a double quote.'
    $workspace = 'WorkspaceId is required for AMA deployment'
    $cases = @(
        @{ Id = 'B1'; Title = 'the first three backups each return a summary'; Expected = 'Success,items=1,cleaned=0;Success,items=1,cleaned=0;Success,items=1,cleaned=0;kept=3' }
        @{ Id = 'B2'; Title = 'the third backup removes one of two versions'; Expected = 'Success,items=1,cleaned=0;Success,items=1,cleaned=0;Success,items=1,cleaned=1;kept=2' }
        @{ Id = 'B3'; Title = 'an item without a type gives a failed summary'; Expected = 'Failed,items=0,cleaned=0;archive=' }
        @{ Id = 'B4'; Title = 'a first backup with -WhatIf returns a summary'; Expected = 'Success,items=1,cleaned=0;kept=0' }
        @{ Id = 'B5'; Title = 'an action with a backup before it is not refused'; Expected = 'Success,refusal=,backup=True,exit=0' }

        @{ Id = 'P1'; Title = 'one record'; Expected = 'error=;total=1;unique=1;list=True:1;score=0;same=True' }
        @{ Id = 'P2'; Title = 'five equal records'; Expected = 'error=;total=5;unique=1;list=True:1;score=1;same=True' }
        @{ Id = 'P3'; Title = 'two patterns in one category'; Expected = 'error=;total=2;unique=2;list=True:1;score=1;same=True' }
        @{ Id = 'P4'; Title = 'two categories, none with a high score'; Expected = 'error=;total=2;unique=2;list=True:2;score=0;same=True' }
        @{ Id = 'P5'; Title = 'two categories, one with a high score'; Expected = 'error=;total=3;unique=2;list=True:2;score=0.5;same=True' }
        @{ Id = 'P6'; Title = 'two categories, both with a high score'; Expected = 'error=;total=5;unique=2;list=True:2;score=1;same=True' }
        @{ Id = 'P7'; Title = 'a blank line between records'; Expected = 'error=;total=3;unique=2;list=True:2;score=0.5;same=True' }
        @{ Id = 'P8'; Title = 'an empty log'; Expected = 'error=;total=0;unique=0;list=True:0;score=0;same=True' }
        @{ Id = 'W1'; Title = 'a wrong -LogPath is logged to the default log, and no file is created there'; Expected = 'error=True;created=False;default=1;named=0' }
        @{ Id = 'W2'; Title = 'with a global log path the error goes to that log only'; Expected = 'error=True;created=False;default=0;named=1' }
        @{ Id = 'W4'; Title = 'an empty global log path counts as unset'; Expected = 'error=True;created=False;default=1;named=0' }
        @{ Id = 'W3'; Title = 'a failed analysis does not change the analyzed log'; Expected = 'error=True;same=True;default=1;named=0' }

        @{ Id = 'R1'; Title = 'an object without an ID is skipped, and its values are not logged'
            Expected = "REM_CaptureTopProcesses|[WARNING] Could not determine a suitable LookupID from an input item of type 'System.Management.Automation.PSCustomObject' with the fields: Source, Message|leaked=False" }
        @{ Id = 'R2'; Title = 'a hashtable without an ID is skipped, and its values are not logged'
            Expected = "REM_CaptureTopProcesses|[WARNING] Could not determine a suitable LookupID from an input item of type 'System.Collections.Hashtable' with the fields: Keys|leaked=False" }
        @{ Id = 'R3'; Title = 'an object without fields is skipped'
            Expected = "REM_CaptureTopProcesses|[WARNING] Could not determine a suitable LookupID from an input item of type 'System.Management.Automation.PSCustomObject' with the fields: |leaked=False" }
        @{ Id = 'R5'; Title = 'line breaks and control characters in a field name become spaces'
            Expected = "REM_CaptureTopProcesses|[WARNING] Could not determine a suitable LookupID from an input item of type 'System.Management.Automation.PSCustomObject' with the fields: a b c d e|leaked=False" }
        @{ Id = 'R6'; Title = 'an item whose ID is null gets no action from a rule without an ID'
            Expected = "REM_B:With ID|[WARNING] Could not determine a suitable LookupID from an input item of type 'System.Management.Automation.PSCustomObject' with the fields: MatchedIssueId|leaked=False" }
        @{ Id = 'R7'; Title = 'the workflow refuses an executable rule without an action ID, and handles the next item'; Expected = 'Failed:ExecutableNotAllowlisted,ManualActionRequired:' }
        @{ Id = 'R4'; Title = 'a JSON rule without an action ID gives its action, and the next item gives its own'; Expected = ':No ID,REM_B:With ID||leaked=False' }

        @{ Id = 'L1'; Title = 'a first root cause without an ID gives way to IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L2'; Title = 'a first root cause with a blank ID gives way to IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L3'; Title = 'a null first root cause gives way to IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L4'; Title = 'a hashtable with SuggestedRemediationId'; Expected = 'REM_S,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L5'; Title = 'a hashtable with MatchedIssueId'; Expected = 'REM_M,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L6'; Title = 'a hashtable with IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L7'; Title = 'a hashtable whose first root cause is a hashtable'; Expected = 'REM_C,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L8'; Title = 'a null MatchedIssueId gives way to IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L9'; Title = 'a blank MatchedIssueId gives way to IssueId'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L10'; Title = 'an item whose only ID is blank is skipped, also with a rule for a blank ID'; Expected = 'REM_NEXT;warnings=1;split=0' }
        @{ Id = 'L11'; Title = 'an ID with a line break finds its rule and splits no log line'; Expected = 'REM_L,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L12'; Title = 'control characters and line breaks in an ID without a rule are logged as spaces'; Expected = 'REM_NEXT;warnings=0;split=0;logged=Q a b c d e' }
        @{ Id = 'L13'; Title = 'with four IDs SuggestedRemediationId counts'; Expected = 'REM_S,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L14'; Title = 'without SuggestedRemediationId the first root cause counts'; Expected = 'REM_C,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L15'; Title = 'MatchedIssueId comes before IssueId'; Expected = 'REM_M,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L19'; Title = 'an item with a blank ID and a field GetType is skipped'; Expected = 'REM_NEXT;warnings=1;split=0' }
        @{ Id = 'L20'; Title = 'a type name with a line break is not logged'; Expected = 'REM_NEXT;warnings=1;split=0' }
        @{ Id = 'L17'; Title = 'root causes that are one object are passed over'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L18'; Title = 'an empty list of root causes is passed over'; Expected = 'REM_I,REM_NEXT;warnings=0;split=0' }
        @{ Id = 'L16'; Title = 'the workflow handles matches without MatchedIssueId, and names MatchedIssueId, IssueId or Pattern'; Expected = 'Completed;I=REM_I,Pattern=REM_S,I=REM_I,M=REM_M' }

        @{ Id = 'G1'; Title = 'ServiceCrashUnexpected has its service name'; Expected = 'REM_RestartService_Generic(ServiceName=himds)' }
        @{ Id = 'G2'; Title = 'ServiceRestartLoop has its service name'; Expected = 'REM_CheckServiceRecoveryOptions(ServiceName=himds)' }
        @{ Id = 'G3'; Title = 'RCA_ServiceCrash_Dependency has the service name of the original issue'; Expected = 'REM_CheckServiceDependencies(CrashedServiceName=himds)' }
        @{ Id = 'G4'; Title = 'ExtensionInstallFailure has its extension name'; Expected = 'REM_RetryExtensionDeployment(ExtensionName=AMA)' }
        @{ Id = 'G5'; Title = 'ArcAgentDisconnected has a list of two services'; Expected = 'REM_RestartArcAgent(Services=himds+AzureConnectedMachineAgent)' }
        @{ Id = 'G6'; Title = 'CertificateExpiringSoon has the thumbprint'; Expected = 'REM_RenewCertificate(CertificateName=AB12)' }
        @{ Id = 'G7'; Title = 'PolicyAssignmentNonCompliant has its policy name'; Expected = 'REM_ReapplyPolicyAssignment(PolicyName=pol)' }
        @{ Id = 'G8'; Title = 'LowDiskSpaceSystemDrive has the parameters of both rules'; Expected = 'REM_RunDiskCleanup(Args=/sagerun:1),REM_ClearTempFiles(TargetDrive=C:)' }
        @{ Id = 'G9'; Title = 'DNSResolutionFailure has the DNS server'; Expected = 'REM_TestDNS(PrimaryResolver=10.0.0.4)' }
        @{ Id = 'G10'; Title = 'CPUSustainedHigh has its number of seconds'; Expected = 'REM_CaptureTopProcesses(SampleSeconds=60)' }
        @{ Id = 'G11'; Title = 'the log names the parameter of a built-in rule, not its value'; Expected = 'same=True;split=0;value=False;line=True' }
        @{ Id = 'G12'; Title = 'the log names the parameter of a JSON rule, not its value'; Expected = 'same=True;split=0;value=False;line=True' }
        @{ Id = 'G13'; Title = 'a string ID keeps the reference, with a warning'; Expected = 'REM_RestartService_Generic(ServiceName=$InputContext.MatchedItem.ServiceName);warnings=1' }
        @{ Id = 'G14'; Title = 'an item without the field keeps the reference, with a warning'; Expected = 'REM_RestartService_Generic(ServiceName=$InputContext.MatchedItem.ServiceName);warnings=1' }
        @{ Id = 'G15'; Title = 'a JSON parameter named Keys does not hide the others'; Expected = 'REM_K(Keys=k1,ServiceName=himds)' }
        @{ Id = 'G16'; Title = 'the three sample JSON rules resolve'; Expected = 'REM_JSON_Action(MessageSnippet=text),REM_JSON_CPUCapture(SampleSeconds=90),REM_JSON_RestartAgent(ServiceSource=agent)' }
        @{ Id = 'G17'; Title = 'ConfirmationRequired false stays false, and a missing one is true'; Expected = 'False,True' }
        @{ Id = 'G18'; Title = 'a null ConfirmationRequired is true'; Expected = 'True' }
        @{ Id = 'E1'; Title = 'a manual action with a parameter Args starts nothing'; Expected = 'ManualActionRequired;starts=' }
        @{ Id = 'E2'; Title = 'an executable action starts with the arguments of the allowlist, not with its parameter Args'; Expected = 'Success;starts=whoami.exe /user' }

        @{ Id = 'O1alone'; Title = 'a complete call returns a command'; Expected = 'went on;results=1;error=' }
        @{ Id = 'O2Continuealone'; Title = 'an app ID without a secret ends the script with Continue'; Expected = 'started;named=True' }
        @{ Id = 'O2Stopalone'; Title = 'an app ID without a secret ends the script with Stop'; Expected = 'started;named=True' }
        @{ Id = 'O2SilentlyContinuealone'; Title = 'an app ID without a secret returns no command with SilentlyContinue'; Expected = "went on;results=0;error=$pair" }
        @{ Id = 'O2Ignorealone'; Title = 'an app ID without a secret returns no command with Ignore'; Expected = "went on;results=0;error=$pair" }
        @{ Id = 'O3alone'; Title = 'a secret without an app ID returns no command with SilentlyContinue'; Expected = "went on;results=0;error=$pair" }
        @{ Id = 'O4SilentlyContinuealone'; Title = 'a refused value returns no command with SilentlyContinue'; Expected = "went on;results=0;error=$quote" }
        @{ Id = 'O4Ignorealone'; Title = 'a refused value returns no command with Ignore'; Expected = "went on;results=0;error=$quote" }
        @{ Id = 'O5'; Title = 'a try catches the missing secret with each error action'; Expected = (@("caught $pair") * 4) -join '|' }
        @{ Id = 'O6'; Title = 'the error record names the module file, not the line of the caller'; Expected = 'New-ArcDeployment.ps1;caller=False' }

        @{ Id = 'A1alone'; Title = 'a deployment with a workspace runs each step'; Expected = 'went on;results=1;Success;;prerequisites,backup,install,ama' }
        @{ Id = 'A2alone'; Title = 'a deployment without AMA needs no workspace'; Expected = 'went on;results=1;Success;;prerequisites,backup,install' }
        @{ Id = 'A3SilentlyContinuealone'; Title = 'AMA without a workspace runs no step with SilentlyContinue'; Expected = "went on;results=1;Failed;$workspace;" }
        @{ Id = 'A3Ignorealone'; Title = 'AMA without a workspace runs no step with Ignore'; Expected = "went on;results=1;Failed;$workspace;" }
        @{ Id = 'A3Continuealone'; Title = 'AMA without a workspace ends the script with Continue'; Expected = 'started;named=True' }
        @{ Id = 'A3Stopalone'; Title = 'AMA without a workspace ends the script with Stop'; Expected = 'started;named=True' }
    )
    $rows = foreach ($case in $cases) { foreach ($shell in $shellCases) { $case + $shell } }
}

Describe 'Small or missing input in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell'))
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'smallinput')
        $null = [System.IO.Directory]::CreateDirectory($work)

        # A plain script for one O or A case.
        $alone = @'
param([string]$Source, [string]$Out, [string]$Case, [string]$Setting)
$global:AzureArcFramework_LogPath = "$Out.log"
Import-Module ([System.IO.Path]::Combine($Source, 'AzureArcFramework.psd1')) -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework
[System.IO.File]::WriteAllText($Out, 'started')
if ($Case -like 'O*') {
    # Az.Accounts counts as installed, so its missing-module error does not come first.
    function global:Get-Module { [CmdletBinding()] param([string]$Name, [switch]$ListAvailable) [pscustomobject]@{ Name = $Name } }
    $call = @{ ServerName = 'SRV1'; ResourceGroupName = 'rg'; SubscriptionId = 's'; Location = 'l'; TenantId = 't'; Confirm = $false; WarningAction = 'SilentlyContinue' }
    if ($Setting) { $call.ErrorAction = $Setting }
    switch ($Case) { 'O2' { $call.ServicePrincipalAppId = 'app' } 'O3' { $call.ServicePrincipalSecret = [securestring]::new() } 'O4' { $call.ResourceGroupName = 'a"b' } }
    $Error.Clear()
    $result = New-ArcDeployment @call
    $text = if ($Error.Count -gt 0) { ([string]$Error[0].Exception.Message) -replace ' New-ArcDeployment refuses.*' }
    [System.IO.File]::WriteAllText($Out, "went on;results=$(@($result | Where-Object { $_.OnboardingCommand }).Count);error=$text")
    return
}
function global:Add-Step { param([string]$Name) [System.IO.File]::AppendAllText($Out, ",$Name") }
& $module {
    function script:Test-ArcPrerequisites { param($ServerName, $WorkspaceId) Add-Step 'prerequisites'; @{ Success = $true } }
    function script:Backup-ArcConfiguration { param($ServerName) Add-Step 'backup'; @{ Path = $null } }
    function script:Install-ArcAgentInternal { param($ServerName, $Config) Add-Step 'install'; @{ Success = $true } }
    function script:Install-AMAExtension { param($ServerName, $WorkspaceId) Add-Step 'ama'; @{ Success = $true } }
    function script:Set-DataCollectionRules { param($ServerName, $WorkspaceId, $RuleType) @{ Status = 'Success'; Changes = @() } }
    function script:Test-DeploymentHealth { param($ServerName, [switch]$ValidateAMA) @{ Success = $true } }
}
$call = @{ ServerName = 'SRV1'; Confirm = $false }
if ($Case -ne 'A2') { $call.DeployAMA = $true }
if ($Case -eq 'A1') { $call.WorkspaceId = 'ws' }
if ($Setting) { $global:ErrorActionPreference = $Setting }
$result = Deploy-ArcAgent @call
$global:ErrorActionPreference = 'Continue'
$steps = [System.IO.File]::ReadAllText($Out) -replace '^started,?'
[System.IO.File]::WriteAllText($Out, "went on;results=$(@($result | Where-Object { $null -ne $_ }).Count);$($result.Status);$($result.PSObject.Properties['Error'].Value);$steps")
'@
        $scenarios = @'
param([string]$Source, [string]$Work)
$edition = $PSVersionTable.PSEdition
$Work = [System.IO.Path]::Combine($Work, "cases-$edition")
$env:TEMP = $env:TMP = [System.IO.Path]::Combine($Work, 'temp')
$null = [System.IO.Directory]::CreateDirectory($env:TEMP)
Import-Module ([System.IO.Path]::Combine($Source, 'AzureArcFramework.psd1')) -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework
Remove-Variable -Name AzureArcFramework_LogPath -Scope Global -ErrorAction SilentlyContinue

# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) $text = try { & $Body } catch { "threw: $($_.Exception.Message)" }; [pscustomobject]@{ Name = $Name; Text = [string]$text } }
function Get-Path { param([string]$Name) [System.IO.Path]::Combine($Work, $Name) }

# The plain scripts run at the same time as the cases below.
$runs = foreach ($case in 'O1', 'O2 Continue', 'O2 Stop', 'O2 SilentlyContinue', 'O2 Ignore', 'O3 SilentlyContinue', 'O4 SilentlyContinue', 'O4 Ignore',
    'A1', 'A2', 'A3 SilentlyContinue', 'A3 Ignore', 'A3 Continue', 'A3 Stop') {
    $id, $setting = $case -split ' '
    $name = if ($id -eq 'O3') { $id } else { "$id$setting" }
    $start = [System.Diagnostics.ProcessStartInfo]::new([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
    $start.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$([System.IO.Path]::Combine((Split-Path $Work), 'alone.ps1'))`" -Source `"$Source`" -Out `"$(Get-Path $name)`" -Case $id$(if ($setting) { " -Setting $setting" })"
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    [pscustomobject]@{ Name = $name; Process = $process; Read = @($process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()) }
}

# B: backups.
$file = Get-Path 'item.txt'; [System.IO.File]::WriteAllText($file, 'x')
$items = @(@{ Type = 'File'; Path = $file })
function Get-Backup {
    param([string]$Folder, [object[]]$Items = $items, [int]$Max = 3, [switch]$WhatIf)
    $call = @{ OperationId = 'op'; BackupPathBase = Get-Path $Folder; ItemsToBackup = $Items; MaxBackupVersions = $Max; LogPath = Get-Path 'backup.log'; WhatIf = $WhatIf }
    $r = @(try { & $module { param($c) Backup-OperationState @c } $call } catch { })
    if ($r.Count -ne 1 -or $null -eq $r[0]) { return "summaries=$($r.Count)" }
    "$($r[0].Status),items=$($r[0].BackedUpItems.Count),cleaned=$($r[0].VersionsCleaned.Count)"
    if ($Folder -eq 'b3') { "archive=$($r[0].BackupArchive)" }
}
function Get-Kept { param([string]$Folder) $path = [System.IO.Path]::Combine((Get-Path $Folder), 'op'); "kept=$(if ([System.IO.Directory]::Exists($path)) { [System.IO.Directory]::GetDirectories($path).Count } else { 0 })" }
foreach ($max in 3, 2) {
    $folder = "b$(4 - $max)"
    # The version folder's name holds the second.
    Get-Case $folder.ToUpper() { @(foreach ($n in 1..3) { if ($n -gt 1) { Start-Sleep -Milliseconds 1100 }; Get-Backup $folder -Max $max }; Get-Kept $folder) -join ';' }
}
Get-Case 'B3' { @(Get-Backup 'b3' -Items @(@{ Path = $file })) -join ';' }
Get-Case 'B4' { @(Get-Backup 'b4' -WhatIf; Get-Kept 'b4') -join ';' }
$allowlist = Get-Path 'allowlist.json'
[System.IO.File]::WriteAllText($allowlist, '{"schemaVersion":1,"executables":{"REM_T":{"file":"whoami.exe","arguments":["/user"]}}}')
Get-Case 'B5' {
    $action = [pscustomobject]@{ RemediationActionId = 'REM_T'; Title = 't'; Description = 'd'; ImplementationType = 'Executable'; TargetScriptPath = 'whoami.exe'; TargetFunction = ''; ResolvedParameters = @{} }
    $call = @{ ApprovedAction = $action; BackupStateBeforeExecution = $true; BackupItems = $items; BackupPath = Get-Path 'b5'; ActionAllowlistPath = $allowlist; LogPath = Get-Path 'action.log'; Confirm = $false }
    $r = & $module { param($f, $c) . $f; Start-RemediationAction @c } ([System.IO.Path]::Combine($Source, 'remediation', 'Start-RemediationAction.ps1')) $call
    "$($r.Status),refusal=$($r.PolicyRefusal),backup=$($r.BackupSuccessful),exit=$($r.ExitCode)"
}

# E: Start-Process only notes what it gets. The rule names other arguments than the allowlist.
$starts = [System.Collections.Generic.List[string]]::new()
& $module { param($List) $script:StartList = $List; function script:Start-Process { param($FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru) $script:StartList.Add("$([System.IO.Path]::GetFileName($FilePath)) $ArgumentList"); [pscustomobject]@{ ExitCode = 0 } } } $starts
foreach ($type in 'Manual', 'Executable') {
    Get-Case $(if ($type -eq 'Manual') { 'E1' } else { 'E2' }) {
        $starts.Clear()
        $file = Get-Path "start-$type.json"
        [System.IO.File]::WriteAllText($file, "{`"remediationRules`":[{`"AppliesToId`":`"T`",`"RemediationActionId`":`"REM_T`",`"Title`":`"t`",`"Description`":`"d`",`"ImplementationType`":`"$type`",`"TargetScriptPath`":`"whoami.exe`",`"Parameters`":{`"Args`":`"/all`"}}]}")
        $r = & $module { param($folder, $rules, $allowlist, $log)
            . ([System.IO.Path]::Combine($folder, 'Get-RemediationAction.ps1')); . ([System.IO.Path]::Combine($folder, 'Start-RemediationAction.ps1'))
            $action = (Get-RemediationAction -InputObject 'T' -RemediationRulesPath $rules -LogPath $log).SuggestedActions[0]
            if ($action.ResolvedParameters['Args'] -cne '/all') { throw 'the action has no parameter Args' }
            Start-RemediationAction -ApprovedAction $action -ActionAllowlistPath $allowlist -LogPath $log -Confirm:$false
        } ([System.IO.Path]::Combine($Source, 'remediation')) $file $allowlist (Get-Path 'start.log')
        "$($r.Status);starts=$($starts -join '|')"
    }
}
& $module { Remove-Item Function:\Start-Process }

# P: small logs. One storage line scores 0.2, one network line 0.4; 0.5 is high.
$storage = 'error: disk failure'; $network = 'error: network timeout'
function Get-Bytes { param([string]$Path) [System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($Path)) }
function Get-Analysis {
    param([string[]]$Lines)
    $log = Get-Path "log-$([guid]::NewGuid().ToString('N')).log"
    [System.IO.File]::WriteAllText($log, (@($Lines) -join "`n"))
    $before = Get-Bytes $log
    $r = Invoke-AIPatternAnalysis -LogPath $log -WarningAction SilentlyContinue 6>$null
    "error=$($r.PSObject.Properties['Error'].Value);total=$($r.Statistics.TotalErrors);unique=$($r.Statistics.UniquePatterns);list=$($r.Patterns -is [array]):$(@($r.Patterns).Count);score=$($r.Statistics.AnomalyScore);same=$((Get-Bytes $log) -ceq $before)"
}
Get-Case 'P1' { Get-Analysis $storage }
Get-Case 'P2' { Get-Analysis (@($storage) * 5) }
Get-Case 'P3' { Get-Analysis $network, 'error: network down' }
Get-Case 'P4' { Get-Analysis $storage, $network }
Get-Case 'P5' { Get-Analysis $storage, $network, $network }
Get-Case 'P6' { Get-Analysis $storage, $storage, $storage, $network, $network }
Get-Case 'P7' { Get-Analysis $storage, '', $network, $network }
Get-Case 'P8' { Get-Analysis '' }

# W: where a failure is logged. Each count is of the lines this case added.
$default = [System.IO.Path]::Combine($env:TEMP, 'AzureArcFramework', 'Default.log'); $named = Get-Path 'named.log'
function Get-FailureCount { param([string]$Path) if ([System.IO.File]::Exists($Path)) { @([System.IO.File]::ReadAllLines($Path) -match 'AI pattern analysis failed').Count } else { 0 } }
function Get-Failure {
    param([string]$Log, [scriptblock]$Check)
    $counts = (Get-FailureCount $default), (Get-FailureCount $named)
    $r = Invoke-AIPatternAnalysis -LogPath $Log -WarningAction SilentlyContinue 6>$null
    "error=$([bool]$r.PSObject.Properties['Error'].Value);$(& $Check);default=$((Get-FailureCount $default) - $counts[0]);named=$((Get-FailureCount $named) - $counts[1])"
}
$missing = Get-Path 'missing.log'
Get-Case 'W1' { Get-Failure $missing { "created=$([System.IO.File]::Exists($missing))" } }
[System.IO.File]::Delete($missing)
$global:AzureArcFramework_LogPath = $named
Get-Case 'W2' { Get-Failure $missing { "created=$([System.IO.File]::Exists($missing))" } }
$global:AzureArcFramework_LogPath = ''
[System.IO.File]::Delete($missing)
Get-Case 'W4' { Get-Failure $missing { "created=$([System.IO.File]::Exists($missing))" } }
Remove-Variable -Name AzureArcFramework_LogPath -Scope Global
$whole = Get-Path 'whole.log'; [System.IO.File]::WriteAllText($whole, $storage); $bytes = Get-Bytes $whole
& $module { function script:Get-PatternRecords { param($LogLines, $DaysToAnalyze) throw 'records boom' } }
Get-Case 'W3' { Get-Failure $whole { "same=$((Get-Bytes $whole) -ceq $bytes)" } }

# R: items without a usable ID.
function Get-Action {
    param([object[]]$InputObject, [string]$Rules)
    $log = Get-Path "lookup-$([guid]::NewGuid().ToString('N')).log"
    $call = @{ InputObject = $InputObject; LogPath = $log; ErrorAction = 'Stop' }
    if ($Rules) { $call.RemediationRulesPath = $Rules }
    $r = @(& $module { param($f, $c) . $f; Get-RemediationAction @c } ([System.IO.Path]::Combine($Source, 'remediation', 'Get-RemediationAction.ps1')) $call)
    $actions = @($r | ForEach-Object { $_.SuggestedActions } | ForEach-Object { if ($Rules) { "$($_.RemediationActionId):$($_.Title)" } else { $_.RemediationActionId } })
    "$($actions -join ',')|$(@([System.IO.File]::ReadAllLines($log) -match '\[WARNING\]' -replace '^\[[^\]]*\] ') -join '|')|leaked=$([System.IO.File]::ReadAllText($log).Contains('secret text'))"
}
Get-Case 'R1' { Get-Action ([pscustomobject]@{ Source = 'agent'; Message = 'secret text' }), 'CPUSustainedHigh' }
Get-Case 'R2' { Get-Action @{ Keys = 'secret text' }, 'CPUSustainedHigh' }
Get-Case 'R3' { Get-Action ([pscustomobject]@{}), 'CPUSustainedHigh' }
Get-Case 'R5' { Get-Action ([pscustomobject]@{ "a`nb`rc$([char]27)d$([char]0x2028)e" = 1 }), 'CPUSustainedHigh' }
$rules = Get-Path 'rules.json'
[System.IO.File]::WriteAllText($rules, '{"remediationRules":[{"AppliesToId":"A","Title":"No ID"},{"AppliesToId":"B","RemediationActionId":"REM_B","Title":"With ID"}]}')
Get-Case 'R4' { Get-Action 'A', 'B' -Rules $rules }
Get-Case 'R6' { Get-Action ([pscustomobject]@{ MatchedIssueId = $null }), 'B' -Rules $rules }
Get-Case 'R7' {
    $patterns = Get-Path 'patterns.json'; $signature = '"DataSignatures":[{"Property":"Message","Operator":"Contains","Value":"marker"}]'
    [System.IO.File]::WriteAllText($patterns, "{`"issuePatterns`":[{`"IssueId`":`"A`",`"Severity`":`"Low`",`"Description`":`"a`",$signature},{`"IssueId`":`"B`",`"Severity`":`"Low`",`"Description`":`"b`",$signature}]}")
    $actions = Get-Path 'workflow-rules.json'; $more = '"Description":"d","Impact":"Low","SuccessCriteria":"s"'
    [System.IO.File]::WriteAllText($actions, "{`"remediationRules`":[{`"AppliesToId`":`"A`",`"Title`":`"a`",`"ImplementationType`":`"Executable`",`"TargetScriptPath`":`"whoami.exe`",$more},{`"AppliesToId`":`"B`",`"RemediationActionId`":`"REM_B`",`"Title`":`"b`",`"ImplementationType`":`"Manual`",`"TargetScriptPath`":`"`",$more}]}")
    $r = Start-AIRemediationWorkflow -InputData @([pscustomobject]@{ Source = 'app'; Message = 'marker' }) -RemediationMode Automatic -IssuePatternDefinitionsPath $patterns -RemediationRulesPath $actions -LogPath (Get-Path 'workflow.log') -WarningAction SilentlyContinue 6>$null
    @($r.RemediationResults | ForEach-Object { "$($_.Status):$($_.PolicyRefusal)" }) -join ','
}

# L and G call the function as the R rows do. Returns the action plans and the lines of its log.
function Get-Plan {
    param([object[]]$InputObject, [string]$Rules, [int]$Max = 1)
    $log = Get-Path "plan-$([guid]::NewGuid().ToString('N')).log"
    $call = @{ InputObject = $InputObject; LogPath = $log; ErrorAction = 'Stop'; MaxActionsPerInput = $Max }
    if ($Rules) { $call.RemediationRulesPath = $Rules }
    $r = @(& $module { param($f, $c) . $f; Get-RemediationAction @c } ([System.IO.Path]::Combine($Source, 'remediation', 'Get-RemediationAction.ps1')) $call)
    @{ Actions = @($r | ForEach-Object { $_.SuggestedActions } | ForEach-Object { $_ }); Lines = [System.IO.File]::ReadAllLines($log); Log = [System.IO.File]::ReadAllText($log) }
}
function Get-Split { param($Plan) @($Plan.Lines -notmatch '^\[\d{4}-').Count }
function Get-WarningCount { param($Plan) @($Plan.Lines -match '^\[[^\]]*\] \[WARNING\]').Count }

# L: each ID has a rule of its own, and so has the blank one.
$lookup = Get-Path 'lookup.json'
$ids = @{ S = 'S'; C = 'C'; M = 'M'; I = 'I'; NEXT = 'NEXT'; L = "L`nX"; BLANK = ' ' }
[System.IO.File]::WriteAllText($lookup, (ConvertTo-Json -Depth 5 @{ remediationRules = @(foreach ($key in $ids.Keys) { @{ AppliesToId = $ids[$key]; RemediationActionId = "REM_$key"; Title = 't'; Description = 'd'; ImplementationType = 'Manual' } }) }))
function Get-Lookup { param($Item) $plan = Get-Plan $Item, 'NEXT' -Rules $lookup; "$(@($plan.Actions | ForEach-Object { $_.RemediationActionId }) -join ',');warnings=$(Get-WarningCount $plan);split=$(Get-Split $plan)" }
$cause = [pscustomobject]@{ RootCauseRuleId = 'C' }
Get-Case 'L1' { Get-Lookup ([pscustomobject]@{ PotentialRootCauses = @([pscustomobject]@{ Text = 'x' }); IssueId = 'I' }) }
Get-Case 'L2' { Get-Lookup ([pscustomobject]@{ PotentialRootCauses = @([pscustomobject]@{ RootCauseRuleId = ' ' }); IssueId = 'I' }) }
Get-Case 'L3' { Get-Lookup ([pscustomobject]@{ PotentialRootCauses = @($null, $cause); IssueId = 'I' }) }
Get-Case 'L4' { Get-Lookup @{ SuggestedRemediationId = 'S' } }
Get-Case 'L5' { Get-Lookup @{ MatchedIssueId = 'M' } }
Get-Case 'L6' { Get-Lookup @{ IssueId = 'I' } }
Get-Case 'L7' { Get-Lookup @{ PotentialRootCauses = @(@{ RootCauseRuleId = 'C' }) } }
Get-Case 'L8' { Get-Lookup ([pscustomobject]@{ MatchedIssueId = $null; IssueId = 'I' }) }
Get-Case 'L9' { Get-Lookup ([pscustomobject]@{ MatchedIssueId = ' '; IssueId = 'I' }) }
Get-Case 'L10' { Get-Lookup ([pscustomobject]@{ MatchedIssueId = ' ' }) }
Get-Case 'L11' { Get-Lookup ([pscustomobject]@{ IssueId = "L`nX" }) }
Get-Case 'L12' {
    $plan = Get-Plan ([pscustomobject]@{ IssueId = "Q`na$([char]27)b$([char]0x2028)c$([char]0x2029)d$([char]0x202E)e" }), 'NEXT' -Rules $lookup
    "$(@($plan.Actions | ForEach-Object { $_.RemediationActionId }) -join ',');warnings=$(Get-WarningCount $plan);split=$(Get-Split $plan);logged=$(@($plan.Lines -match 'No matching' -replace '^.*LookupID ''|''\.$') -join '|')"
}
Get-Case 'L13' { Get-Lookup ([pscustomobject]@{ IssueId = 'I'; MatchedIssueId = 'M'; PotentialRootCauses = @($cause); SuggestedRemediationId = 'S' }) }
Get-Case 'L14' { Get-Lookup ([pscustomobject]@{ IssueId = 'I'; MatchedIssueId = 'M'; PotentialRootCauses = @($cause) }) }
Get-Case 'L15' { Get-Lookup ([pscustomobject]@{ IssueId = 'I'; MatchedIssueId = 'M' }) }
Get-Case 'L19' { Get-Lookup ([pscustomobject]@{ MatchedIssueId = ' '; GetType = 'x' }) }
Get-Case 'L20' { Get-Lookup ([pscustomobject]@{ PSTypeName = "T`nforged"; Text = 'x' }) }
Get-Case 'L17' { Get-Lookup ([pscustomobject]@{ PotentialRootCauses = $cause; IssueId = 'I' }) }
Get-Case 'L18' { Get-Lookup ([pscustomobject]@{ PotentialRootCauses = @(); IssueId = 'I' }) }
Get-Case 'L16' {
    $stage = Get-Path 'Find-IssuePatterns.ps1'
    [System.IO.File]::WriteAllText($stage, 'function Find-IssuePatterns { param($InputData, $LogPath) [pscustomobject]@{ IssueId = ''I'' }; [pscustomobject]@{ SuggestedRemediationId = ''S'' }; [pscustomobject]@{ MatchedIssueId = '' ''; IssueId = ''I'' }; [pscustomobject]@{ MatchedIssueId = ''M''; IssueId = ''I'' } }')
    $r = Start-AIRemediationWorkflow -InputData @([pscustomobject]@{ Source = 'app' }) -RemediationMode Automatic -FindIssuePatternsPath $stage -RemediationRulesPath $lookup -LogPath (Get-Path 'lookup-workflow.log') -WarningAction SilentlyContinue 6>$null
    "$($r.OverallStatus);$(@($r.RemediationsAttempted | ForEach-Object { "$($_.RecommendationId)=$($_.RemediationActionId)" }) -join ',')"
}

# G: rule parameters.
function Get-Parameter { param($Plan) @(foreach ($a in $Plan.Actions) { $bag = $a.ResolvedParameters; "$($a.RemediationActionId)($(@(foreach ($name in ($bag.PSBase.Keys | Sort-Object)) { "$name=$(@($bag[$name]) -join '+')" }) -join ','))" }) -join ',' }
function Get-Match { param([string]$Id, [hashtable]$Fields) [pscustomobject]@{ MatchedIssueId = $Id; MatchedItem = [pscustomobject]$Fields } }
Get-Case 'G1' { Get-Parameter (Get-Plan (Get-Match 'ServiceCrashUnexpected' @{ ServiceName = 'himds' })) }
Get-Case 'G2' { Get-Parameter (Get-Plan (Get-Match 'ServiceRestartLoop' @{ ServiceName = 'himds' })) }
Get-Case 'G3' { Get-Parameter (Get-Plan ([pscustomobject]@{ PotentialRootCauses = @([pscustomobject]@{ RootCauseRuleId = 'RCA_ServiceCrash_Dependency' }); OriginalIssue = (Get-Match 'x' @{ ServiceName = 'himds' }) })) }
Get-Case 'G4' { Get-Parameter (Get-Plan (Get-Match 'ExtensionInstallFailure' @{ ExtensionName = 'AMA' })) }
Get-Case 'G5' { Get-Parameter (Get-Plan 'ArcAgentDisconnected') }
Get-Case 'G6' { Get-Parameter (Get-Plan (Get-Match 'CertificateExpiringSoon' @{ Thumbprint = 'AB12' })) }
Get-Case 'G7' { Get-Parameter (Get-Plan (Get-Match 'PolicyAssignmentNonCompliant' @{ PolicyName = 'pol' })) }
Get-Case 'G8' { Get-Parameter (Get-Plan 'LowDiskSpaceSystemDrive' -Max 2) }
Get-Case 'G9' { Get-Parameter (Get-Plan (Get-Match 'DNSResolutionFailure' @{ DNSServer = '10.0.0.4' })) }
Get-Case 'G10' { Get-Parameter (Get-Plan 'CPUSustainedHigh') }
$parameterRules = Get-Path 'parameters.json'
[System.IO.File]::WriteAllText($parameterRules, '{"remediationRules":[{"AppliesToId":"J","RemediationActionId":"REM_J","Parameters":{"ServiceName":"$InputContext.MatchedItem.ServiceName"}},{"AppliesToId":"K","RemediationActionId":"REM_K","Parameters":{"Keys":"k1","ServiceName":"himds"}},{"AppliesToId":"F","RemediationActionId":"REM_F","ConfirmationRequired":false},{"AppliesToId":"N","RemediationActionId":"REM_N","ConfirmationRequired":null}]}')
function Get-LoggedValue {
    param($Plan, [string]$Value)
    "same=$($Plan.Actions[0].ResolvedParameters['ServiceName'] -ceq $Value);split=$(Get-Split $Plan);value=$($Plan.Log.Contains('raw-value'));line=$($Plan.Log.Contains('Resolved parameter ''ServiceName'' from reference ''$InputContext.MatchedItem.ServiceName''.'))"
}
$value = "raw-value`n[2027-01-01 00:00:00] [INFO] forged`nx"
Get-Case 'G11' { Get-LoggedValue (Get-Plan (Get-Match 'ServiceCrashUnexpected' @{ ServiceName = $value })) $value }
Get-Case 'G12' { Get-LoggedValue (Get-Plan (Get-Match 'J' @{ ServiceName = $value }) -Rules $parameterRules) $value }
Get-Case 'G13' { $plan = Get-Plan 'ServiceCrashUnexpected'; "$(Get-Parameter $plan);warnings=$(Get-WarningCount $plan)" }
Get-Case 'G14' { $plan = Get-Plan (Get-Match 'ServiceCrashUnexpected' @{ Other = 1 }); "$(Get-Parameter $plan);warnings=$(Get-WarningCount $plan)" }
Get-Case 'G15' { Get-Parameter (Get-Plan 'K' -Rules $parameterRules) }
Get-Case 'G16' {
    $sample = [System.IO.Path]::Combine($Source, '..', '..', 'tests', 'Powershell', 'fixtures', 'remediation_rules_sample.json')
    Get-Parameter (Get-Plan (Get-Match 'JSONDetected' @{ Message = 'text' }), (Get-Match 'CPUSustainedHighJson' @{ DurationSeconds = 90 }), ([pscustomobject]@{ MatchedIssueId = 'AgentPrefixDown'; Source = 'agent' }) -Rules $sample)
}
Get-Case 'G17' { @((Get-Plan 'F', 'J' -Rules $parameterRules).Actions | ForEach-Object { $_.ConfirmationRequired }) -join ',' }
Get-Case 'G18' { @((Get-Plan 'N' -Rules $parameterRules).Actions | ForEach-Object { $_.ConfirmationRequired }) -join ',' }

# O5: inside a try.
function global:Get-Module { [CmdletBinding()] param([string]$Name, [switch]$ListAvailable) [pscustomobject]@{ Name = $Name } }
$deployment = @{ ServerName = 'SRV1'; ResourceGroupName = 'rg'; SubscriptionId = 's'; Location = 'l'; TenantId = 't'; ServicePrincipalAppId = 'app'; Confirm = $false; WarningAction = 'SilentlyContinue' }
Get-Case 'O5' { @(foreach ($setting in 'Continue', 'Stop', 'SilentlyContinue', 'Ignore') { try { $null = New-ArcDeployment @deployment -ErrorAction $setting; 'returned' } catch { "caught $($_.Exception.Message)" } }) -join '|' }
Get-Case 'O6' { try { $null = New-ArcDeployment @deployment; 'returned' } catch { "$([System.IO.Path]::GetFileName($_.InvocationInfo.ScriptName));caller=$($_.InvocationInfo.Line.Contains('@deployment'))" } }
Remove-Item Function:\Get-Module

foreach ($run in $runs) {
    $ended = $run.Process.WaitForExit(120000)
    if (-not $ended) { $run.Process.Kill() }
    Get-Case "$($run.Name)alone" {
        if (-not $ended) { return 'timed out' }
        $text = [System.IO.File]::ReadAllText((Get-Path $run.Name))
        if ($run.Name -notmatch '^(O2|A3)(Continue|Stop)$') { return $text }
        # The shell wraps and decorates the message, so only its letters are compared.
        $message = if ($run.Name -like 'O2*') { 'Both ServicePrincipalAppId and ServicePrincipalSecret must be provided' } else { 'WorkspaceId is required for AMA deployment' }
        "$text;named=$(($run.Read[1].Result -replace '\x1b\[[\d;]*m' -replace '[^A-Za-z]').Contains(($message -replace '[^A-Za-z]')))"
    }
}
'@
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($work, 'alone.ps1'), $alone)
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        foreach ($run in (Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{ Source = $source; Work = $work })) { $script:Runs[$run.Shell] = $run }
    }

    It '<Id> <Title> in <Edition>' -ForEach $rows {
        $run = $script:Runs[$Edition]
        $run.Edition | Should -BeExactly $Edition
        ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
        $found = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Id })
        $found.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
        $found[0].Text | Should -BeExactly $Expected
    }
}

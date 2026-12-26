# tests/Powershell/unit/InstallTls.TwoShells.Tests.ps1
#
# TLS 1.2 for the module installs and for Test-SslConnection, and the Pester version that the two
# scripts accept, in Windows PowerShell 5.1 and in PowerShell 7. Nothing is installed: the child
# takes one function out of its script with the parser, and Install-Module and Get-Module are
# stand-ins that record what they get.
#
# "Old" is the session value of an old host: SSL 3.0 and TLS 1.0. PowerShell 7 refuses SSL 3.0, so
# it starts with TLS 1.0 there. 0 leaves the choice to Windows. 15360 is TLS 1.2 and TLS 1.3.
#
# On a current Windows the one-argument call ignores the session value, so the loopback rows cannot show
# the defect of an old host. The rows on the arguments of AuthenticateAsClient do.

BeforeDiscovery {
    $shells = @(
        @{ Shell = 'Desktop'; Major = 5; Old = 240 }
        @{ Shell = 'Core'; Major = 7; Old = 192 }
    )
}

Describe 'TLS 1.2 for installs and connection checks in <Shell>' -ForEach $shells {
    BeforeAll {
        $repoRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..'))
        . ([System.IO.Path]::Combine($repoRoot, 'tests', 'Powershell', '_support', 'Invoke-InBothShells.ps1'))

        $child = @'
param([string]$RepoRoot, [int]$Old)
$ErrorActionPreference = 'Continue'

function Get-FunctionText([string]$Path, [string]$Name) {
    $tokens = $null
    $errors = $null
    $file = [System.IO.Path]::Combine($RepoRoot, $Path)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true).Extent.Text
}
function Set-Protocol([int]$Value) { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]$Value }
function Get-Protocol { [int][Net.ServicePointManager]::SecurityProtocol }

. ([scriptblock]::Create((Get-FunctionText 'install.ps1' 'Install-Dependencies')))
. ([scriptblock]::Create((Get-FunctionText 'scripts/Initialize-DevEnvironment.ps1' 'Initialize-PowerShellEnvironment')))
. ([scriptblock]::Create((Get-FunctionText 'src/Powershell/core/Test-ArcConnectivity.ps1' 'Test-SslConnection')))

function Get-Module {
    [CmdletBinding()]
    param([switch]$ListAvailable, [string[]]$Name, [Microsoft.PowerShell.Commands.ModuleSpecification[]]$FullyQualifiedName)
    foreach ($entry in $script:installed) {
        if ($Name -and $entry.Name -eq $Name[0]) { $entry }
        if ($FullyQualifiedName -and $entry.Name -eq $FullyQualifiedName[0].Name -and [version]$entry.Version -ge $FullyQualifiedName[0].Version) { $entry }
    }
}
function Install-Module {
    [CmdletBinding()]
    param([string]$Name, [string]$RequiredVersion, [string]$MinimumVersion, [switch]$Force, [switch]$AllowClobber, [switch]$SkipPublisherCheck)
    $skip = if ($PSBoundParameters.ContainsKey('SkipPublisherCheck')) { [string]$SkipPublisherCheck } else { 'not passed' }
    $script:calls += @{ Name = $Name; MinimumVersion = $MinimumVersion; Force = [bool]$Force; Skip = $skip; Protocol = Get-Protocol }
    if ($Name -eq $script:failing) { Write-Error "no download for $Name" }
}

function Invoke-Install([string]$Case, [scriptblock]$Command, [int]$Start, [object[]]$Installed = @(), [string]$Failing = '') {
    $script:calls = @()
    $script:installed = $Installed
    $script:failing = $Failing
    $thrown = ''
    Set-Protocol $Start
    try { & $Command *>&1 | Out-Null } catch { $thrown = [string]$_.Exception.Message }
    @{ Case = $Case; Calls = $script:calls; Thrown = $thrown; After = Get-Protocol }
}

$az = 'Az.Accounts', 'Az.ConnectedMachine', 'Az.Monitor' | ForEach-Object { @{ Name = $_; Version = '9.0.0' } }
$tools = 'PSScriptAnalyzer', 'platyPS' | ForEach-Object { @{ Name = $_; Version = '0.0.1' } }
$oldPester = '3.4.0', '5.2.2' | ForEach-Object { @{ Name = 'Pester'; Version = $_ } }
$goodPester = @{ Name = 'Pester'; Version = '5.3.0' }
$setup = { Install-Dependencies }
$setupDev = { Install-Dependencies -Dev }
$bootstrap = { Initialize-PowerShellEnvironment }

Invoke-Install 'setup-old' $setup $Old
Invoke-Install 'setup-zero' $setup 0
Invoke-Install 'setup-new' $setup 15360
Invoke-Install 'setup-fail' $setup $Old -Failing 'Az.Accounts'
Invoke-Install 'dev-old-pester' $setupDev $Old -Installed ($az + $oldPester)
Invoke-Install 'dev-good-pester' $setupDev $Old -Installed ($az + $tools + $goodPester)
Invoke-Install 'dev-fail-pester' $setupDev $Old -Installed $az -Failing 'Pester'
Invoke-Install 'dev-fail-tool' $setupDev $Old -Installed ($az + $goodPester) -Failing 'PSScriptAnalyzer'
Invoke-Install 'bootstrap-old' $bootstrap $Old -Installed $oldPester
Invoke-Install 'bootstrap-zero' $bootstrap 0
Invoke-Install 'bootstrap-new' $bootstrap 15360

# The module that ships Test-SslConnection runs in strict mode.
function Test-Strict([string]$HostName, [int]$Port = 443) {
    Set-StrictMode -Version Latest
    Test-SslConnection -HostName $HostName -Port $Port
}

# A real handshake with a listener that accepts TLS 1.2 only.
$rsa = [System.Security.Cryptography.RSA]::Create(2048)
$request = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest('CN=localhost', $rsa,
    [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
$selfSigned = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
# The listener needs a stored key, so the certificate is read back from a PFX.
$certificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(, $selfSigned.Export('Pfx'))
foreach ($start in $Old, 0) {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    # Windows PowerShell 5.1 can change the value 240 for the whole process when it opens a runspace, so this
    # runspace is opened before the start value is set.
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $server = [powershell]::Create()
    $server.Runspace = $runspace
    $null = $server.AddScript({
            param($listener, $certificate)
            $client = $listener.AcceptTcpClient()
            # A client that gives up before its first byte must not leave this read waiting.
            $client.ReceiveTimeout = 5000
            $stream = New-Object System.Net.Security.SslStream($client.GetStream(), $false)
            try {
                $stream.AuthenticateAsServer($certificate, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
                $null = $stream.ReadByte()
            }
            catch {
                $reason = $_.Exception
                while ($null -ne $reason.InnerException) { $reason = $reason.InnerException }
                "$($reason.GetType().Name) $($reason.HResult): $($reason.Message)"
            }
            finally { $stream.Dispose(); $client.Close() }
        }).AddArgument($listener).AddArgument($certificate)
    $pending = $server.BeginInvoke()
    try {
        Set-Protocol $start
        $before = Get-Protocol
        $answer = Test-Strict -HostName 'localhost' -Port $listener.LocalEndpoint.Port
        $listenerError = if ($pending.AsyncWaitHandle.WaitOne(10000)) { [string]$server.EndInvoke($pending) } else { 'it did not end' }
        @{ Case = "handshake-$start"; Before = $before; After = Get-Protocol; Success = $answer.Success; Protocol = [string]$answer.Protocol; Error = [string]$answer.Error; ListenerError = $listenerError }
    }
    finally {
        $listener.Stop()
        $server.Dispose()
        $runspace.Dispose()
    }
}
$certificate.Reset()

# From here on New-Object gives the function stand-ins, and the stream records its arguments.
function New-Object {
    param([string]$TypeName, [object[]]$ArgumentList)
    if ($TypeName -eq 'System.Net.Sockets.TcpClient') {
        $fake = [pscustomobject]@{ AsyncWaitHandle = [pscustomobject]@{} }
        $fake.AsyncWaitHandle | Add-Member -MemberType ScriptMethod -Name WaitOne -Value { $true }
        $fake | Add-Member -MemberType ScriptMethod -Name BeginConnect -Value { $this }
        foreach ($name in 'EndConnect', 'GetStream', 'Close') { $fake | Add-Member -MemberType ScriptMethod -Name $name -Value { } }
        return $fake
    }
    $fake = [pscustomobject]@{ SslProtocol = 'Tls12' }
    $fake | Add-Member -MemberType ScriptMethod -Name AuthenticateAsClient -Value {
        $script:arguments = @($args | ForEach-Object { if ($null -eq $_) { 'null' } elseif ($_ -is [enum]) { "$($_.GetType().Name) $([int]$_)" } else { [string]$_ } })
    }
    $fake
}
foreach ($start in $Old, 0, 15360) {
    $script:arguments = @()
    Set-Protocol $start
    $null = Test-Strict -HostName 'arc.example'
    @{ Case = "arguments-$start"; Arguments = $script:arguments; After = Get-Protocol }
}
'@
        $work = Join-Path $TestDrive "install-tls-$Shell"
        $null = New-Item -ItemType Directory -Path $work -Force
        $scriptPath = Join-Path $work 'child.ps1'
        [System.IO.File]::WriteAllText($scriptPath, $child, (New-Object System.Text.UTF8Encoding($false)))
        $run = Invoke-InBothShells -ScriptPath $scriptPath -WorkingDirectory $work -Shell $Shell -Argument @{ RepoRoot = $repoRoot; Old = $Old }

        function Get-Case([string]$Name) {
            $found = @($run.Result | Where-Object { $_.Case -eq $Name })
            if ($found.Count -ne 1) { throw "The child returned $($found.Count) results for '$Name'. Its error: $($run.Error)" }
            $found[0]
        }
    }

    It 'S1 runs the child in the shell of this block' {
        $run.Error | Should -BeNullOrEmpty
        $run.ExitCode | Should -Be 0
        $run.Edition | Should -BeExactly $Shell
        ([version]$run.Version).Major | Should -Be $Major
    }

    It 'I1 install.ps1 adds TLS 1.2 before its first install and keeps the old protocols' {
        $case = Get-Case 'setup-old'
        $case.Calls.Name -join ',' | Should -BeExactly 'Az.Accounts,Az.ConnectedMachine,Az.Monitor'
        $case.Calls[0].Protocol | Should -Be ($Old + 3072)
        $case.After | Should -Be ($Old + 3072)
    }

    It 'I2 install.ps1 leaves the choice to Windows when the session does' {
        $case = Get-Case 'setup-zero'
        @($case.Calls).Count | Should -Be 3
        $case.Calls[0].Protocol | Should -Be 0
        $case.After | Should -Be 0
    }

    It 'I4 install.ps1 changes nothing when TLS 1.2 and TLS 1.3 are on' {
        $case = Get-Case 'setup-new'
        $case.Calls[0].Protocol | Should -Be 15360
        $case.After | Should -Be 15360
    }

    It 'I3 install.ps1 stops at the first Az module that does not install' {
        $case = Get-Case 'setup-fail'
        $case.Thrown | Should -BeExactly 'no download for Az.Accounts'
        $case.Calls.Name -join ',' | Should -BeExactly 'Az.Accounts'
    }

    It 'P1 install.ps1 -Dev asks for Pester 5.3.0 or later when only older versions are there' {
        $case = Get-Case 'dev-old-pester'
        $case.Thrown | Should -BeExactly ''
        $case.Calls.Name -join ',' | Should -BeExactly 'Pester,PSScriptAnalyzer,platyPS'
        $case.Calls[0].MinimumVersion | Should -BeExactly '5.3.0'
        $case.Calls[0].Force | Should -BeTrue
    }

    It 'P2 install.ps1 -Dev skips the publisher check for Pester only' {
        (Get-Case 'dev-old-pester').Calls.Skip -join ',' | Should -BeExactly 'True,not passed,not passed'
        (Get-Case 'setup-old').Calls.Skip -join ',' | Should -BeExactly 'not passed,not passed,not passed'
    }

    It 'P3 install.ps1 -Dev keeps Pester 5.3.0 and any version of the other tools' {
        $case = Get-Case 'dev-good-pester'
        $case.Thrown | Should -BeExactly ''
        @($case.Calls).Count | Should -Be 0
    }

    It 'P4 install.ps1 -Dev stops when <Module> does not install' -ForEach @(
        @{ Module = 'Pester'; Failure = 'dev-fail-pester' }
        @{ Module = 'PSScriptAnalyzer'; Failure = 'dev-fail-tool' }
    ) {
        $case = Get-Case $Failure
        $case.Thrown | Should -BeExactly "no download for $Module"
        $case.Calls.Name -join ',' | Should -BeExactly $Module
    }

    It 'B1 Initialize-DevEnvironment.ps1 adds TLS 1.2 before its first install and keeps the old protocols' {
        $case = Get-Case 'bootstrap-old'
        $case.Calls.Name -join ',' | Should -BeExactly 'Pester,PSScriptAnalyzer,platyPS,Az.Accounts,Az.ConnectedMachine,Az.Monitor'
        $case.Calls[0].Protocol | Should -Be ($Old + 3072)
        $case.After | Should -Be ($Old + 3072)
    }

    It 'B2 Initialize-DevEnvironment.ps1 leaves the choice to Windows when the session does' {
        $case = Get-Case 'bootstrap-zero'
        @($case.Calls).Count | Should -Be 6
        $case.Calls[0].Protocol | Should -Be 0
        $case.After | Should -Be 0
    }

    It 'B4 Initialize-DevEnvironment.ps1 changes nothing when TLS 1.2 and TLS 1.3 are on' {
        $case = Get-Case 'bootstrap-new'
        $case.Calls[0].Protocol | Should -Be 15360
        $case.After | Should -Be 15360
    }

    It 'B3 Initialize-DevEnvironment.ps1 skips the publisher check for Pester only' {
        (Get-Case 'bootstrap-old').Calls.Skip -join ',' | Should -BeExactly 'True,not passed,not passed,not passed,not passed,not passed'
    }

    It 'T1 Test-SslConnection offers the protocols of the session and TLS 1.2' {
        $case = Get-Case "arguments-$Old"
        $case.Arguments -join ',' | Should -BeExactly "arc.example,null,SslProtocols $($Old + 3072),False"
        $case.After | Should -Be $Old
    }

    It 'T2 Test-SslConnection leaves the choice to Windows when the session does' {
        $case = Get-Case 'arguments-0'
        $case.Arguments -join ',' | Should -BeExactly 'arc.example'
        $case.After | Should -Be 0
    }

    It 'T4 Test-SslConnection offers TLS 1.2 and TLS 1.3 when both are on' {
        (Get-Case 'arguments-15360').Arguments -join ',' | Should -BeExactly 'arc.example,null,SslProtocols 15360,False'
    }

    It 'T3 Test-SslConnection connects to a listener that accepts TLS 1.2 only (start value <Start>)' -ForEach @(
        @{ Start = 'old' }
        @{ Start = '0' }
    ) {
        $value = if ($Start -eq 'old') { $Old } else { 0 }
        $case = Get-Case "handshake-$value"
        $case.Before | Should -Be $value
        $case.After | Should -Be $value
        $case.Error | Should -BeExactly '' -Because "the listener reported '$($case.ListenerError)'"
        $case.Success | Should -BeTrue
        $case.Protocol | Should -BeExactly 'Tls12'
    }
}

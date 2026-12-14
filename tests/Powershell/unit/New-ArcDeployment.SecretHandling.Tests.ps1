# tests/Powershell/unit/New-ArcDeployment.SecretHandling.Tests.ps1
#
# AR-01: New-ArcDeployment must never turn the service principal secret into plain
# text. The command it returns and displays carries an inert placeholder instead.
#
# N-2 (PR-69): every operator value that appears in the command is a single-quoted
# PowerShell literal, and values that Windows PowerShell 5.1 can split or alter, or
# that a NUL would cut short, when passing them to a native program are refused. The
# second Describe below pins both.
#
# This file dot-sources only core/New-ArcDeployment.ps1. It imports no module, so
# nothing is written to ProgramData or the host.

Describe 'New-ArcDeployment service principal secret handling' {
    BeforeAll {
        . "$PSScriptRoot/../../../src/Powershell/core/New-ArcDeployment.ps1"

        # Low-entropy sentinel: unique enough to search for, useless as a credential.
        $script:SecretSentinel = 'arcws0-sentinel-value'
        $script:SecretPattern = [regex]::Escape($script:SecretSentinel)
        $script:SecretPlaceholder = '<SERVICE_PRINCIPAL_SECRET>'
        $script:AppId = 'sp-app-id-0000'

        $script:BaseParams = @{
            ServerName        = 'SERVER-SP-01'
            ResourceGroupName = 'arc-rg'
            SubscriptionId    = '<subscription-id>'
            Location          = 'eastus'
            TenantId          = '<tenant-id>'
            AzcmagentPath     = 'azcmagent'
        }

        # Keep the Az.Accounts soft check from reaching Write-Error, which terminates
        # under the ErrorActionPreference=Stop that GitHub Actions sets for pwsh steps.
        Mock Get-Module { [pscustomobject]@{ Name = 'Az.Accounts' } } -ParameterFilter { $Name -contains 'Az.Accounts' }
    }

    Context 'when called with <Mode>' -ForEach @(
        @{ Mode = 'WhatIf'; Switches = @{ WhatIf = $true } }
        @{ Mode = 'ConfirmFalse'; Switches = @{ Confirm = $false } }
    ) {
        BeforeAll {
            $params = $script:BaseParams.Clone()
            $params.ServicePrincipalAppId = $script:AppId
            $params.ServicePrincipalSecret = ConvertTo-SecureString -String $script:SecretSentinel -AsPlainText -Force
            foreach ($key in $Switches.Keys) {
                $params[$key] = $Switches[$key]
            }

            # Emit debug records too, so stream 5 is actually observed.
            $DebugPreference = 'Continue'
            $infoRecords = $null
            $warningRecords = $null
            $captured = New-ArcDeployment @params -Verbose `
                -InformationVariable infoRecords -InformationAction SilentlyContinue `
                -WarningVariable warningRecords -WarningAction SilentlyContinue 4>&1 5>&1
            $DebugPreference = 'SilentlyContinue'

            $result = @($captured | Where-Object { $_.PSObject.Properties.Name -contains 'OnboardingCommand' })
            $verboseText = @($captured | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { $_.Message }) -join "`n"
            $debugText = @($captured | Where-Object { $_ -is [System.Management.Automation.DebugRecord] } | ForEach-Object { $_.Message }) -join "`n"
            $warningText = @($warningRecords | ForEach-Object { $_.Message }) -join "`n"
            $informationText = @($infoRecords | ForEach-Object { [string]$_.MessageData }) -join "`n"
        }

        It 'returns exactly one deployment record' {
            $result.Count | Should -Be 1
        }

        It 'does not put the secret in OnboardingCommand' {
            $result[0].OnboardingCommand | Should -Not -Match $script:SecretPattern
        }

        It 'does not put the secret in the serialized result' {
            ($result[0] | ConvertTo-Json -Depth 5) | Should -Not -Match $script:SecretPattern
        }

        It 'does not write the secret to the information stream' {
            # The stream must carry the command, or this check would be vacuous.
            $informationText | Should -Match 'connect --resource-group'
            $informationText | Should -Not -Match $script:SecretPattern
        }

        It 'does not write the secret to the verbose, warning or debug streams' {
            # Verbose and warning capture must work, or these checks would be vacuous.
            $verboseText | Should -Match 'SERVER-SP-01'
            $verboseText | Should -Not -Match $script:SecretPattern
            $warningText | Should -Not -BeNullOrEmpty
            $warningText | Should -Not -Match $script:SecretPattern
            # The function writes no debug records today; this guards future additions.
            $debugText | Should -Not -Match $script:SecretPattern
        }

        It 'keeps the service principal id in OnboardingCommand' {
            $result[0].OnboardingCommand | Should -BeLike ("*--service-principal-id '{0}'*" -f $script:AppId)
        }

        It 'puts the placeholder in OnboardingCommand' {
            $result[0].OnboardingCommand | Should -BeLike ('*--service-principal-secret "{0}"*' -f $script:SecretPlaceholder)
        }
    }

    It 'rejects a service principal app id without a secret' {
        $params = $script:BaseParams.Clone()
        { New-ArcDeployment @params -ServicePrincipalAppId $script:AppId -Confirm:$false } |
            Should -Throw '*Both ServicePrincipalAppId and ServicePrincipalSecret must be provided*'
    }

    It 'rejects a service principal secret without an app id' {
        $params = $script:BaseParams.Clone()
        $secret = ConvertTo-SecureString -String $script:SecretSentinel -AsPlainText -Force
        { New-ArcDeployment @params -ServicePrincipalSecret $secret -Confirm:$false } |
            Should -Throw '*Both ServicePrincipalAppId and ServicePrincipalSecret must be provided*'
    }

    It 'adds no service principal arguments when the app id is blank and no secret is given' {
        $params = $script:BaseParams.Clone()
        $result = New-ArcDeployment @params -ServicePrincipalAppId ' ' -Confirm:$false `
            -InformationAction SilentlyContinue -WarningAction SilentlyContinue
        $result.OnboardingCommand | Should -Not -BeLike '*--service-principal-*'
    }

    It 'contains no SecureString-to-plaintext conversion' {
        $sourcePath = Join-Path $PSScriptRoot '../../../src/Powershell/core/New-ArcDeployment.ps1'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path -LiteralPath $sourcePath).ProviderPath, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty

        $function = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-ArcDeployment'
            }, $true)
        $function | Should -Not -BeNullOrEmpty

        $commandNames = @($function.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst]
                }, $true) | ForEach-Object { $_.GetCommandName() })
        $commandNames | Should -Not -Contain 'ConvertFrom-SecureString'

        $memberNames = @($function.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.MemberExpressionAst]
                }, $true) | ForEach-Object { $_.Member.Extent.Text })
        foreach ($forbidden in @(
                'SecureStringToBSTR', 'SecureStringToGlobalAllocUnicode', 'SecureStringToCoTaskMemUnicode',
                'PtrToStringBSTR', 'PtrToStringAuto', 'PtrToStringUni', 'PtrToStringAnsi', 'GetNetworkCredential')) {
            $memberNames | Should -Not -Contain $forbidden
        }

        # [NetworkCredential]::new('', $s).Password and New-Object NetworkCredential
        # also expose the plain text, so the type may not be named at all.
        $typeNames = @($function.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.TypeExpressionAst] -or
                    $node -is [System.Management.Automation.Language.TypeConstraintAst]
                }, $true) | ForEach-Object { $_.TypeName.FullName })
        $typeNames | Where-Object { $_ -like '*NetworkCredential' } | Should -BeNullOrEmpty
        $stringValues = @($function.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
                }, $true) | ForEach-Object { $_.Value })
        $stringValues | Where-Object { $_ -like '*NetworkCredential' } | Should -BeNullOrEmpty
    }
}

Describe 'New-ArcDeployment onboarding command quoting' {
    BeforeAll {
        . "$PSScriptRoot/../../../src/Powershell/core/New-ArcDeployment.ps1"

        # Same soft-check guard as the Describe above.
        Mock Get-Module { [pscustomobject]@{ Name = 'Az.Accounts' } } -ParameterFilter { $Name -contains 'Az.Accounts' }

        $script:QBase = @{
            ServerName        = 'SERVER-Q-01'
            ResourceGroupName = 'arc-rg'
            SubscriptionId    = 'sub-0000'
            Location          = 'eastus'
            TenantId          = 'tenant-0000'
            AzcmagentPath     = 'azcmagent'
        }
        # One value holding a subexpression, a ';' command, a backtick, a space and an apostrophe.
        $script:Hostile = 'x$(Write-Output PWNED);Write-Output PWNED2 `$HOME a''b'
        $script:FlagOf = @{
            ResourceGroupName     = '--resource-group'
            SubscriptionId        = '--subscription-id'
            Location              = '--location'
            TenantId              = '--tenant-id'
            ServicePrincipalAppId = '--service-principal-id'
            CorrelationId         = '--correlation-id'
            Cloud                 = '--cloud'
            ProxyUrl              = '--proxy-url'
            ProxyBypass           = '--proxy-bypass'
        }

        # Parameters on a clone of the base set, so a row overrides a base parameter
        # instead of binding it a second time.
        function script:New-QParams([hashtable]$Set) {
            $p = $script:QBase.Clone()
            foreach ($k in $Set.Keys) { $p[$k] = $Set[$k] }
            if ($p.ContainsKey('ServicePrincipalAppId') -and -not $p.ContainsKey('ServicePrincipalSecret')) {
                $p.ServicePrincipalSecret = ConvertTo-SecureString -String 'q-sentinel-value' -AsPlainText -Force
            }
            $p
        }
        function script:Invoke-Q([hashtable]$Params) {
            New-ArcDeployment @Params -Confirm:$false -InformationAction SilentlyContinue -WarningAction SilentlyContinue
        }
        function script:Get-QParse([string]$Command) {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$errors)
            [pscustomobject]@{
                Errors         = @($errors).Count
                Statements     = @($ast.EndBlock.Statements).Count
                SubExpressions = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.SubExpressionAst] }, $true)).Count
                Commands       = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            }
        }
        function script:Get-QArgument($Parse, [string]$Flag) {
            $elements = $Parse.Commands[0].CommandElements
            for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                if ([string]::Equals($elements[$i].Extent.Text, $Flag, [StringComparison]::Ordinal)) { return $elements[$i + 1] }
            }
            return $null
        }
        function script:Assert-QLiteral($Element, [string]$Expected) {
            $Element | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
            $Element.StringConstantType | Should -Be 'SingleQuoted'
            [string]::Equals($Element.Value, $Expected, [StringComparison]::Ordinal) | Should -BeTrue -Because 'the literal must hold the operator value unchanged'
        }
    }

    It 'keeps a tag value x$(Write-Output PWNED) literal (card proof)' {
        $r = Invoke-Q (New-QParams @{ Tags = @{ k = 'x$(Write-Output PWNED)' } })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        $parse.SubExpressions | Should -Be 0
        Assert-QLiteral (Get-QArgument $parse '--tags') 'k=x$(Write-Output PWNED)'
    }

    It 'joins the tags as Key=Value pairs separated by commas, without inner quotes (card proof)' {
        $r = Invoke-Q (New-QParams @{ Tags = @{ a = '1'; b = 'Team A' } })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        $element = Get-QArgument $parse '--tags'
        $element.StringConstantType | Should -Be 'SingleQuoted'
        # Hashtable key order is not fixed, so the pairs are compared sorted.
        @($element.Value -split ',' | Sort-Object) | Should -Be @('a=1', 'b=Team A')
        $element.Value.Contains(';') | Should -BeFalse
        $element.Value.Contains("'") | Should -BeFalse
    }

    It 'quotes <Param> as one literal argument' -ForEach @(
        @{ Param = 'ResourceGroupName'; Extra = @{} }
        @{ Param = 'SubscriptionId'; Extra = @{} }
        @{ Param = 'Location'; Extra = @{} }
        @{ Param = 'TenantId'; Extra = @{} }
        @{ Param = 'ServicePrincipalAppId'; Extra = @{} }
        @{ Param = 'CorrelationId'; Extra = @{} }
        @{ Param = 'Cloud'; Extra = @{} }
        @{ Param = 'ProxyUrl'; Extra = @{} }
        @{ Param = 'ProxyBypass'; Extra = @{ ProxyUrl = 'http://proxy.contoso.com:8080' } }
    ) {
        $set = $Extra.Clone()
        $set[$Param] = $script:Hostile
        $r = Invoke-Q (New-QParams $set)
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        $parse.SubExpressions | Should -Be 0
        Assert-QLiteral (Get-QArgument $parse $script:FlagOf[$Param]) $script:Hostile
    }

    It 'escapes the typographic quote <Code>' -ForEach @(
        @{ Code = 'U+2018'; Point = 0x2018 }
        @{ Code = 'U+2019'; Point = 0x2019 }
        @{ Code = 'U+201A'; Point = 0x201A }
        @{ Code = 'U+201B'; Point = 0x201B }
    ) {
        $q = [string][char]$Point
        $value = "a$q;Write-Output PWNED;$($q)b"
        $r = Invoke-Q (New-QParams @{ ResourceGroupName = $value })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        Assert-QLiteral (Get-QArgument $parse '--resource-group') $value
    }

    It 'escapes an ASCII apostrophe' {
        $r = Invoke-Q (New-QParams @{ ResourceGroupName = "O'Brien-rg" })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        Assert-QLiteral (Get-QArgument $parse '--resource-group') "O'Brien-rg"
    }

    It 'keeps a hostile tag key literal' {
        $key = "x`$(Write-Output PWNED)a'b$([char]0x2019);Write-Output PWNED3"
        $r = Invoke-Q (New-QParams @{ Tags = @{ $key = 'v' } })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        $parse.SubExpressions | Should -Be 0
        Assert-QLiteral (Get-QArgument $parse '--tags') "$key=v"
    }

    It 'emits all tags as one literal argument without inner double quotes' {
        $r = Invoke-Q (New-QParams @{ Tags = @{ a = '1'; b = '2 3' } })
        $parse = Get-QParse $r.OnboardingCommand
        $element = Get-QArgument $parse '--tags'
        $parse.Errors | Should -Be 0
        $element.StringConstantType | Should -Be 'SingleQuoted'
        # --tags is emitted last, so its value is the command's last element.
        [object]::ReferenceEquals($element, $parse.Commands[0].CommandElements[-1]) | Should -BeTrue
        @($element.Value -split ',' | Sort-Object) | Should -Be @('a=1', 'b=2 3')
        $element.Value.Contains('"') | Should -BeFalse
    }

    It 'runs the agent path through the call operator as a literal' {
        $path = "C:\Program Files\x;Write-Output PWNED\a'b$([char]0x2019);Write-Output PWNED3\azcmagent.exe"
        $r = Invoke-Q (New-QParams @{ AzcmagentPath = $path })
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        $parse.Statements | Should -Be 1
        $parse.Commands.Count | Should -Be 1
        $parse.Commands[0].InvocationOperator | Should -Be 'Ampersand'
        Assert-QLiteral $parse.Commands[0].CommandElements[0] $path
    }

    It 'passes every value unchanged to a PowerShell stub when the command runs' {
        # The command's head is this stub's name, not azcmagent; the first assertion
        # checks that the name resolves to the stub function.
        function Invoke-Pr69ArgvStub { , $args }
        (Get-Command -Name Invoke-Pr69ArgvStub).CommandType | Should -Be 'Function'

        $set = @{ AzcmagentPath = 'Invoke-Pr69ArgvStub'; Tags = @{ k = $script:Hostile } }
        foreach ($param in $script:FlagOf.Keys) { $set[$param] = $script:Hostile }
        $r = Invoke-Q (New-QParams $set)

        $out = @(& ([scriptblock]::Create($r.OnboardingCommand)))
        $out.Count | Should -Be 1 -Because 'only the stub may produce output; Write-Output PWNED must not run'
        $argv = @($out[0])
        $argv[0] | Should -BeExactly 'connect'
        $expected = @{} + $script:FlagOf
        $expected['Tags'] = '--tags'
        foreach ($param in $expected.Keys) {
            $index = [array]::IndexOf($argv, $expected[$param])
            $index | Should -BeGreaterThan 0 -Because "$($expected[$param]) must be passed"
            $want = if ($param -eq 'Tags') { "k=$($script:Hostile)" } else { $script:Hostile }
            [string]::Equals([string]$argv[$index + 1], $want, [StringComparison]::Ordinal) | Should -BeTrue -Because "$($expected[$param]) must arrive unchanged"
        }
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a double quote in ResourceGroupName'; Set = @{ ResourceGroupName = 'x"y' }; Expect = 'ResourceGroupName'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in SubscriptionId'; Set = @{ SubscriptionId = 'x"y' }; Expect = 'SubscriptionId'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in Location'; Set = @{ Location = 'x"y' }; Expect = 'Location'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in TenantId'; Set = @{ TenantId = 'x"y' }; Expect = 'TenantId'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in ServicePrincipalAppId'; Set = @{ ServicePrincipalAppId = 'x"y' }; Expect = 'ServicePrincipalAppId'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in CorrelationId'; Set = @{ CorrelationId = 'x"y' }; Expect = 'CorrelationId'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in Cloud'; Set = @{ Cloud = 'x"y' }; Expect = 'Cloud'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in ProxyUrl'; Set = @{ ProxyUrl = 'x"y' }; Expect = 'ProxyUrl'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in ProxyBypass'; Set = @{ ProxyUrl = 'http://proxy.contoso.com:8080'; ProxyBypass = 'x"y' }; Expect = 'ProxyBypass'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in AzcmagentPath'; Set = @{ AzcmagentPath = 'C:\x"y\azcmagent.exe' }; Expect = 'AzcmagentPath'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in a tag key'; Set = @{ Tags = @{ 'x"y' = 'v' } }; Expect = 'Tags key'; Reason = 'contains a double quote' }
        @{ Case = 'a double quote in a tag value'; Set = @{ Tags = @{ k = 'x"y' } }; Expect = 'Tags value'; Reason = 'contains a double quote' }
        @{ Case = 'a trailing backslash in ResourceGroupName'; Set = @{ ResourceGroupName = 'a b\' }; Expect = 'ResourceGroupName'; Reason = 'ends in a backslash' }
        @{ Case = 'a trailing backslash in the only tag value'; Set = @{ Tags = @{ k = 'a b\' } }; Expect = 'Tags value'; Reason = 'ends in a backslash' }
        # The pair reads 'x y\=v', so the joined tags string never ends in a backslash.
        @{ Case = 'a trailing backslash in a tag key'; Set = @{ Tags = @{ 'x y\' = 'v' } }; Expect = 'Tags key'; Reason = 'ends in a backslash' }
        @{ Case = 'a trailing backslash in AzcmagentPath'; Set = @{ AzcmagentPath = 'C:\tools\' }; Expect = 'AzcmagentPath'; Reason = 'ends in a backslash' }
        @{ Case = 'an empty Cloud'; Set = @{ Cloud = '' }; Expect = 'Cloud'; Reason = 'is empty' }
        @{ Case = 'an empty AzcmagentPath'; Set = @{ AzcmagentPath = '' }; Expect = 'AzcmagentPath'; Reason = 'is empty' }
        @{ Case = 'an empty tag value'; Set = @{ Tags = @{ k = '' } }; Expect = 'Tags value'; Reason = 'is empty' }
        @{ Case = 'an empty tag key'; Set = @{ Tags = @{ '' = 'v' } }; Expect = 'Tags key'; Reason = 'is empty' }
        @{ Case = 'a NUL in ResourceGroupName'; Set = @{ ResourceGroupName = "a$([char]0)b" }; Expect = 'ResourceGroupName'; Reason = 'contains a NUL character' }
        @{ Case = 'a NUL in a tag value'; Set = @{ Tags = @{ k = "a$([char]0)b" } }; Expect = 'Tags value'; Reason = 'contains a NUL character' }
        @{ Case = 'a comma in a tag key'; Set = @{ Tags = @{ 'x,y' = 'v' } }; Expect = 'Tags key'; Reason = 'contains a comma' }
        @{ Case = 'a comma in a tag value'; Set = @{ Tags = @{ k = 'x,y' } }; Expect = 'Tags value'; Reason = 'contains a comma' }
        @{ Case = 'an equals sign in a tag key'; Set = @{ Tags = @{ 'x=y' = 'v' } }; Expect = 'Tags key'; Reason = 'contains an equals sign' }
        @{ Case = 'an equals sign in a tag value'; Set = @{ Tags = @{ k = 'x=y' } }; Expect = 'Tags value'; Reason = 'contains an equals sign' }
        # The double-quote check runs after the comma and equals-sign checks, so its reason is the one reported.
        @{ Case = 'a comma and a double quote in a tag value'; Set = @{ Tags = @{ k = 'a,b"' } }; Expect = 'Tags value'; Reason = 'contains a double quote' }
        @{ Case = 'an equals sign and a double quote in a tag value'; Set = @{ Tags = @{ k = 'a=b"' } }; Expect = 'Tags value'; Reason = 'contains a double quote' }
    ) {
        $err = { Invoke-Q (New-QParams $Set) } | Should -Throw -PassThru
        $err.FullyQualifiedErrorId | Should -Be 'OnboardingValueRefused,New-ArcDeployment'
        $err.Exception | Should -BeOfType ([System.ArgumentException])
        $err.Exception.Message | Should -BeLike "$Expect $Reason. *"
    }

    It 'names the comma-separated tags list in a tag refusal' {
        $err = { Invoke-Q (New-QParams @{ Tags = @{ k = 'x,y' } }) } | Should -Throw -PassThru
        $err.FullyQualifiedErrorId | Should -Be 'OnboardingValueRefused,New-ArcDeployment'
        $err.Exception.Message | Should -BeExactly 'Tags value contains a comma. New-ArcDeployment refuses such a value because a tag key or value must pass the same checks wherever it sits in the comma-separated Key=Value list of the tags argument.'
    }

    It 'returns <Want> under <Mode> for ResourceGroupName <Value>' -ForEach @(
        @{ Mode = 'EA-SilentlyContinue'; Value = 'x"y'; Want = 'no command' }
        @{ Mode = 'EA-Ignore'; Value = 'x"y'; Want = 'no command' }
        @{ Mode = 'EAP-SilentlyContinue'; Value = 'x"y'; Want = 'no command' }
        @{ Mode = 'EA-SilentlyContinue'; Value = 'xy'; Want = 'one command' }
        @{ Mode = 'EA-Ignore'; Value = 'xy'; Want = 'one command' }
        @{ Mode = 'EAP-SilentlyContinue'; Value = 'xy'; Want = 'one command' }
    ) {
        $p = New-QParams @{ ResourceGroupName = $Value }
        $info = $null
        $caught = $null
        $objects = @()
        $savedPreference = $ErrorActionPreference
        try {
            switch ($Mode) {
                'EA-SilentlyContinue' {
                    $objects = @(New-ArcDeployment @p -Confirm:$false -ErrorAction SilentlyContinue -InformationVariable info -InformationAction SilentlyContinue -WarningAction SilentlyContinue)
                }
                'EA-Ignore' {
                    $objects = @(New-ArcDeployment @p -Confirm:$false -ErrorAction Ignore -InformationVariable info -InformationAction SilentlyContinue -WarningAction SilentlyContinue)
                }
                'EAP-SilentlyContinue' {
                    $ErrorActionPreference = 'SilentlyContinue'
                    $objects = @(New-ArcDeployment @p -Confirm:$false -InformationVariable info -InformationAction SilentlyContinue -WarningAction SilentlyContinue)
                }
            }
        } catch {
            $caught = $_
        } finally {
            $ErrorActionPreference = $savedPreference
        }
        $commandRecords = @($info | Where-Object { [string]$_.MessageData -like '*connect --resource-group*' })
        $withCommand = @($objects | Where-Object { $_.PSObject.Properties.Name -contains 'OnboardingCommand' })
        if ($Want -eq 'no command') {
            $withCommand.Count | Should -Be 0
            # The record written before the refusal shows the Information stream was captured.
            @($info).Count | Should -BeGreaterThan 0
            $commandRecords.Count | Should -Be 0
            $caught | Should -Not -BeNullOrEmpty -Because 'the refusal must stop the call'
            $caught.FullyQualifiedErrorId | Should -BeLike 'OnboardingValueRefused,*'
        } else {
            $caught | Should -BeNullOrEmpty
            $withCommand.Count | Should -Be 1
            $commandRecords.Count | Should -Be 1
        }
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'a backslash inside ResourceGroupName'; Set = @{ ResourceGroupName = 'a\b' }; Flag = '--resource-group'; Expected = 'a\b' }
        @{ Case = 'typographic double quotes in ResourceGroupName'; Set = @{ ResourceGroupName = "$([char]0x201C)x$([char]0x201D)" }; Flag = '--resource-group'; Expected = "$([char]0x201C)x$([char]0x201D)" }
        @{ Case = 'a proxy URL'; Set = @{ ProxyUrl = 'http://proxy.contoso.com:8080' }; Flag = '--proxy-url'; Expected = 'http://proxy.contoso.com:8080' }
        @{ Case = 'a proxy bypass list'; Set = @{ ProxyUrl = 'http://proxy.contoso.com:8080'; ProxyBypass = 'localhost,127.0.0.1,.contoso.com' }; Flag = '--proxy-bypass'; Expected = 'localhost,127.0.0.1,.contoso.com' }
        @{ Case = 'a tag value with a space'; Set = @{ Tags = @{ Owner = 'Team A' } }; Flag = '--tags'; Expected = 'Owner=Team A' }
        @{ Case = 'a newline in CorrelationId'; Set = @{ CorrelationId = "a`nb" }; Flag = '--correlation-id'; Expected = "a`nb" }
        @{ Case = 'a semicolon in a tag value'; Set = @{ Tags = @{ k = 'a;b' } }; Flag = '--tags'; Expected = 'k=a;b' }
        @{ Case = 'an equals sign in ProxyUrl'; Set = @{ ProxyUrl = 'http://proxy.contoso.com:8080/?a=b' }; Flag = '--proxy-url'; Expected = 'http://proxy.contoso.com:8080/?a=b' }
    ) {
        $r = Invoke-Q (New-QParams $Set)
        $parse = Get-QParse $r.OnboardingCommand
        $parse.Errors | Should -Be 0
        Assert-QLiteral (Get-QArgument $parse $Flag) $Expected
    }

    It 'omits <Case> without refusing it' -ForEach @(
        @{ Case = 'an empty CorrelationId'; Set = @{ CorrelationId = '' }; Flag = '--correlation-id' }
        @{ Case = 'a ProxyBypass given without ProxyUrl'; Set = @{ ProxyBypass = 'a"y' }; Flag = '--proxy-bypass' }
    ) {
        $r = Invoke-Q (New-QParams $Set)
        @($r).Count | Should -Be 1
        $r.OnboardingCommand | Should -Not -BeLike "*$Flag*"
    }

    It 'states in its help that the command is PowerShell syntax and which values it refuses' {
        $sourcePath = Join-Path $PSScriptRoot '../../../src/Powershell/core/New-ArcDeployment.ps1'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path -LiteralPath $sourcePath).ProviderPath, [ref]$tokens, [ref]$parseErrors)
        $function = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-ArcDeployment'
            }, $false)
        $notes = [string]$function.GetHelpContent().Notes
        foreach ($phrase in 'PowerShell syntax', 'single-quoted PowerShell literal', 'double quote, ends in a backslash, is empty or contains a NUL character',
            'separated by commas', 'contains a comma or an equals sign', 'emitted without quotes') {
            $notes.Contains($phrase) | Should -BeTrue -Because "the help NOTES must say '$phrase'"
        }
    }

    It 'states in the Information stream that the command is PowerShell syntax' {
        $info = $null
        $base = $script:QBase.Clone()
        $null = New-ArcDeployment @base -Confirm:$false -InformationVariable info -InformationAction SilentlyContinue -WarningAction SilentlyContinue
        $text = @($info | ForEach-Object { [string]$_.MessageData }) -join "`n"
        $text.Contains('PowerShell syntax') | Should -BeTrue
    }

    It 'tells the reader to run the command in a PowerShell session in <Doc>' -ForEach @(
        @{ Doc = 'docs/Usage.md' }
        @{ Doc = 'README.md' }
        @{ Doc = 'docs/runbooks/Operations-Runbook.md' }
    ) {
        # .NET reads the file, so the read does not go through a Get-Content stub that another test file may leave behind.
        $docPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "../../../$Doc"))
        $lines = [System.IO.File]::ReadAllLines($docPath)
        $lines.Count | Should -BeGreaterThan 0
        $runLines = @($lines | Where-Object {
                $_.Contains('PowerShell session') -and
                ($_.Contains('azcmagent connect') -or $_.Contains('this command') -or $_.Contains('OnboardingCommand'))
            })
        $runLines.Count | Should -BeGreaterThan 0 -Because "$Doc must say to run the generated command in a PowerShell session"
    }
}

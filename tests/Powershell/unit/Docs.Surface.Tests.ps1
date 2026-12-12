# Documented PowerShell calls bind to the exported commands (PR-18; proof for AR-22, AR-52, AR-53, AR-54, AR-113).
#
# Static: the module is imported so each exported function's CommandInfo (parameter names, aliases, parameter sets,
# positions, pipeline input, ValidateSet values) can be read, and each PowerShell fence of an enrolled doc is parsed
# with [Parser]::ParseInput. Nothing in a doc or a tracked script is ever run.
#
# Problems, one string each, '<path>:<doc line>: <KIND> <detail>':
#   PS-PARSE  the fence (or a tracked script) does not parse; a fence that does not parse gets no other check
#   PS-DASH   a command name begins with '-': a multi-line call split without backticks (AR-52)
#   PS-PARAM  a named parameter is neither a parameter nor an alias of the exported command
#   PS-SPLAT  a splatted hashtable key is not a parameter, or @var has no hashtable literal assigned before the call
#   PS-SET    a constant value given by name or in a splatted hashtable is outside the parameter's ValidateSet
#   PS-BIND   no parameter set binds the call: no set holds every named parameter, too many positional arguments,
#             or a mandatory parameter is bound neither by name, by position nor by pipeline input
# Per fence the parse errors come first, then each call in document order: PS-DASH, or PS-PARAM and PS-SPLAT in
# argument order, then PS-SET, then PS-BIND.
#
# Rules worth knowing when a doc fails:
# - Only the module's exported functions are checked, also when written as AzureArcFramework\<Name>; other commands
#   are the Python checker's C1 rule (tests/Python/test_docs_surface.py).
# - A parameter is written in full or as a declared alias. PowerShell also binds an unambiguous prefix; a doc should
#   not rely on it. An unknown parameter is taken to have a value, and plays no part in choosing the parameter set.
# - A splat binds the keys of the nearest '$var = @{ ... }' before the call in the same fence. With no such literal
#   ([ordered]@{}, a hashtable built elsewhere) the splat is unresolved and the call gets no PS-BIND check. Keys added
#   later with '$var.Key = ...' are not seen: the call binds with the literal's keys only. Write the splatted
#   hashtable as one literal next to the call.
# - Values passed by position are not checked against a ValidateSet.
#
# A doc is enrolled in $CheckedDocs by the change that makes it pass. A tracked script that does not parse is listed
# in $KnownUnparsed until the change that fixes or deletes it; the KnownDefect row pins the list's actual problems.

BeforeDiscovery {
    $CheckedDocs = @(
        'README.md'
        'docs/Installation.md'
        'docs/runbooks/Operations-Runbook.md'
    )

    # Each control is a one-fence doc 'control.md' whose fence starts on doc line 2.
    $Controls = @(
        @{ Name = 'param-unknown'; Fence = "Start-ArcTroubleshooter -ServerName 'SRV01' -TroubleshootingConfig @{}"
            Expected = @('control.md:2: PS-PARAM Start-ArcTroubleshooter has no -TroubleshootingConfig') }
        @{ Name = 'param-whatif-unsupported'; Fence = "Get-PredictiveInsights -ServerName 'SRV01' -WhatIf"
            Expected = @('control.md:2: PS-PARAM Get-PredictiveInsights has no -WhatIf') }
        @{ Name = 'param-prefix'; Fence = "Test-DeploymentHealth -ServerName 'SRV01' -Valid"
            Expected = @('control.md:2: PS-PARAM Test-DeploymentHealth has no -Valid') }
        @{ Name = 'param-unknown-takes-value'; Fence = "Start-ArcTroubleshooter -ServerNam 'SRV01'"
            Expected = @('control.md:2: PS-PARAM Start-ArcTroubleshooter has no -ServerNam'
                'control.md:2: PS-BIND Start-ArcTroubleshooter misses -ServerName') }
        @{ Name = 'param-alias'; Fence = "Write-Log -Message 'm' -Path 'C:\x.log'`nNew-RetryBlock -Action { 1 }"
            Expected = @() }
        @{ Name = 'param-common'; Fence = "Get-PredictiveInsights -ServerName 'SRV01' -Verbose -ErrorAction Stop`nNew-ArcDeployment -ServerName 'SRV01' -ResourceGroupName 'rg' -SubscriptionId 'sub' -Location 'eastus' -TenantId 'tid' -WhatIf"
            Expected = @() }
        @{ Name = 'name-case'; Fence = "test-deploymenthealth -servername 'SRV01' -validateama"
            Expected = @() }
        @{ Name = 'name-qualified'; Fence = "AzureArcFramework\Test-DeploymentHealth -ServerName 'SRV01' -Bogus 1"
            Expected = @('control.md:2: PS-PARAM AzureArcFramework\Test-DeploymentHealth has no -Bogus') }
        @{ Name = 'call-operators'; Fence = "& { 'x' }`n. `$profilePath`n& `$command -Bogus"
            Expected = @() }
        @{ Name = 'bind-missing-mandatory'; Fence = "New-ArcDeployment -ServerName 'SRV01'"
            Expected = @('control.md:2: PS-BIND New-ArcDeployment misses -ResourceGroupName, -SubscriptionId, -Location, -TenantId') }
        @{ Name = 'bind-positional-mandatory'; Fence = "Test-DeploymentHealth 'SRV01'"
            Expected = @() }
        @{ Name = 'bind-named-not-a-slot'; Fence = "Test-DeploymentHealth -ServerName 'A' 'B'"
            Expected = @('control.md:2: PS-BIND Test-DeploymentHealth takes 1 positional argument(s), at most 0') }
        @{ Name = 'bind-pipeline-mandatory'; Fence = '$Error[0] | Convert-ErrorToObject'
            Expected = @() }
        @{ Name = 'bind-pipeline-first'; Fence = 'Convert-ErrorToObject -IncludeStackTrace'
            Expected = @('control.md:2: PS-BIND Convert-ErrorToObject misses -ErrorRecord') }
        @{ Name = 'bind-pipeline-not-accepted'; Fence = "'SRV01' | Test-DeploymentHealth"
            Expected = @('control.md:2: PS-BIND Test-DeploymentHealth misses -ServerName') }
        @{ Name = 'bind-positional-overflow'; Fence = "Test-DeploymentHealth 'SRV01' 'SRV02'"
            Expected = @('control.md:2: PS-BIND Test-DeploymentHealth takes 2 positional argument(s), at most 1') }
        @{ Name = 'bind-switch-no-value'; Fence = "Test-DeploymentHealth -ValidateAMA 'SRV01'"
            Expected = @() }
        @{ Name = 'bind-parameter-sets'; Fence = "Test-DocFixture -Name 'a' -Id 1`nTest-DocFixture -Id 1"
            Expected = @('control.md:2: PS-BIND Test-DocFixture has no parameter set with -Name, -Id') }
        @{ Name = 'bind-first-set-reason'; Fence = 'Test-DocFixture'
            Expected = @('control.md:2: PS-BIND Test-DocFixture misses -Name') }
        @{ Name = 'set-rejects'; Fence = "Get-PredictiveInsights -ServerName 'SRV01' -AnalysisType 'Bogus'"
            Expected = @("control.md:2: PS-SET Get-PredictiveInsights -AnalysisType rejects 'Bogus'") }
        @{ Name = 'set-ignores-case'; Fence = "Get-PredictiveInsights -ServerName 'SRV01' -AnalysisType health"
            Expected = @() }
        @{ Name = 'set-colon-form'; Fence = "Get-PredictiveInsights -ServerName 'SRV01' -AnalysisType:Bogus"
            Expected = @("control.md:2: PS-SET Get-PredictiveInsights -AnalysisType rejects 'Bogus'") }
        @{ Name = 'set-splat-rejects'; Fence = "`$params = @{ ServerName = 'SRV01'; AnalysisType = 'Bogus' }`nGet-PredictiveInsights @params"
            Expected = @("control.md:3: PS-SET Get-PredictiveInsights -AnalysisType rejects 'Bogus'") }
        @{ Name = 'dash-top-level'; Fence = "New-ArcDeployment -ServerName 'SRV01' -ResourceGroupName 'rg' -SubscriptionId 'sub' -Location 'eastus' -TenantId 'tid'`n    -Tags @{ Env = 'Test' }"
            Expected = @('control.md:3: PS-DASH -Tags') }
        @{ Name = 'dash-nested'; Fence = "foreach (`$s in 'A') {`n    Test-DeploymentHealth -ServerName `$s`n    -ValidateAMA`n}"
            Expected = @('control.md:4: PS-DASH -ValidateAMA') }
        @{ Name = 'dash-unary-operator'; Fence = "-not `$true`n-1"
            Expected = @() }
        @{ Name = 'parse-error'; Fence = 'Get-PredictiveInsights -Bogus <string>'
            Expected = @('control.md:2: PS-PARSE RedirectionNotSupported') }
        @{ Name = 'nonexported-ignored'; Fence = "Test-ConfigurationDrift -LogPath 'x'`nGet-ChildItem -Bogus"
            Expected = @() }
        @{ Name = 'splat-resolved'; Fence = "`$params = @{ ServerName = 'SRV01'; OutputPath = 'C:\out' }`nStart-ArcTroubleshooter @params -WhatIf"
            Expected = @() }
        @{ Name = 'splat-unknown-key'; Fence = "`$params = @{ ServerNam = 'SRV01' }`nStart-ArcTroubleshooter @params"
            Expected = @('control.md:3: PS-SPLAT Start-ArcTroubleshooter has no -ServerNam (key of @params)'
                'control.md:3: PS-BIND Start-ArcTroubleshooter misses -ServerName') }
        @{ Name = 'splat-unresolved'; Fence = 'Start-ArcTroubleshooter @settings'
            Expected = @('control.md:2: PS-SPLAT Start-ArcTroubleshooter @settings has no hashtable literal assigned before it') }
        @{ Name = 'splat-ordered-unresolved'; Fence = "`$params = [ordered]@{ ServerName = 'SRV01' }`nStart-ArcTroubleshooter @params"
            Expected = @('control.md:3: PS-SPLAT Start-ArcTroubleshooter @params has no hashtable literal assigned before it') }
        @{ Name = 'splat-key-added-later'; Fence = "`$params = @{}`n`$params.ServerName = 'SRV01'`nStart-ArcTroubleshooter @params"
            Expected = @('control.md:4: PS-BIND Start-ArcTroubleshooter misses -ServerName') }
        @{ Name = 'splat-nearest'; Fence = "`$params = @{ Bogus = 1 }`n`$params = @{ ServerName = 'SRV01' }`nStart-ArcTroubleshooter @params`n`$params = @{ Other = 2 }"
            Expected = @() }
        @{ Name = 'splat-binds-mandatory'; Fence = "`$params = @{ WorkspaceId = 'w' }`nStart-ArcTroubleshooter @params"
            Expected = @('control.md:3: PS-BIND Start-ArcTroubleshooter misses -ServerName') }
        @{ Name = 'clean-fence'; Fence = "Import-Module ./src/Powershell/AzureArcFramework.psd1`n`$insights = Get-PredictiveInsights -ServerName 'SRV01' ```n    -AnalysisType Full"
            Expected = @() }
    )
}

BeforeAll {
    # Cmdlets are called module-qualified: earlier files in a shared run leave global stubs of Get-Module,
    # Test-Path and others.
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Microsoft.PowerShell.Management\Join-Path $PSScriptRoot '..\..\..'))
    Microsoft.PowerShell.Core\Import-Module ([System.IO.Path]::Combine($script:RepoRoot, 'src', 'Powershell', 'AzureArcFramework.psd1')) -Force
    $script:Exported = @{}
    foreach ($info in (Microsoft.PowerShell.Core\Get-Module AzureArcFramework).ExportedFunctions.Values) { $script:Exported[$info.Name] = $info }

    $script:KnownUnparsed = @(
        'examples/Basic-Deployment.ps1'  # AR-54: deleted by PR-95
    )

    function script:Get-DocFence {
        # Fence rules of tests/Python/test_docs_surface.py parse_doc: Line is the doc line of the first body line.
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        $fences = [System.Collections.Generic.List[object]]::new()
        $current = $null
        $number = 0
        foreach ($line in $Text -split '\r?\n') {
            $number++
            $marker = [regex]::Match($line, '^\s*```\s*([\w-]*)')
            if ($marker.Success -and $marker.Groups[1].Value -and $null -ne $current) {
                throw "${Path}:${number}: fence opened inside the fence from line $($current.Line - 1)"
            }
            if ($marker.Success -and $null -eq $current) {
                $current = [pscustomobject]@{ Lang = $marker.Groups[1].Value.ToLowerInvariant(); Line = $number + 1; Lines = [System.Collections.Generic.List[string]]::new() }
                $fences.Add($current)
            }
            elseif ($marker.Success) { $current = $null }
            elseif ($null -ne $current) { $current.Lines.Add($line) }
        }
        if ($null -ne $current) { throw "${Path}:$($current.Line - 1): fence never closed" }
        $fences
    }

    function script:Get-ConstantText {
        # The text of a constant string argument, or $null.
        param($Ast)
        if ($Ast -is [System.Management.Automation.Language.PipelineAst] -and $Ast.PipelineElements.Count -eq 1 -and
            $Ast.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
            $Ast = $Ast.PipelineElements[0].Expression
        }
        if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return $Ast.Value }
        $null
    }

    function script:Find-Parameter {
        # The parameter named $Name (full name or alias, any case), or $null.
        param($Info, [string]$Name)
        foreach ($parameter in $Info.Parameters.Values) {
            if ([string]::Equals($parameter.Name, $Name, [StringComparison]::OrdinalIgnoreCase)) { return $parameter }
            foreach ($alias in $parameter.Aliases) {
                if ([string]::Equals($alias, $Name, [StringComparison]::OrdinalIgnoreCase)) { return $parameter }
            }
        }
        $null
    }

    function script:Test-SetValue {
        # $true when $Value is allowed by every ValidateSet on $Parameter.
        param($Parameter, [string]$Value)
        foreach ($set in $Parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] }) {
            $comparison = if ($set.IgnoreCase) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            if (-not @($set.ValidValues | Where-Object { [string]::Equals($_, $Value, $comparison) }).Count) { return $false }
        }
        $true
    }

    function script:Get-BindProblem {
        # '' when a parameter set binds the call, else the reason for the first set that holds every named parameter.
        param($Info, [string[]]$Named, [int]$Positional, [bool]$PipelineInput)
        $sets = @($Info.ParameterSets | Where-Object {
                $names = @($_.Parameters | ForEach-Object Name)
                -not @($Named | Where-Object { $_ -notin $names }).Count
            })
        if (-not $sets.Count) { return "has no parameter set with $(($Named | ForEach-Object { "-$_" }) -join ', ')" }
        $reason = $null
        foreach ($set in $sets) {
            $slots = @($set.Parameters | Where-Object { $_.Position -ge 0 -and $_.Name -notin $Named } | Sort-Object Position)
            if ($Positional -gt $slots.Count) {
                if ($null -eq $reason) { $reason = "takes $Positional positional argument(s), at most $($slots.Count)" }
                continue
            }
            $bound = @($Named) + @($slots | Select-Object -First $Positional | ForEach-Object Name)
            $missing = @($set.Parameters | Where-Object {
                    $_.IsMandatory -and $_.Name -notin $bound -and
                    -not ($PipelineInput -and ($_.ValueFromPipeline -or $_.ValueFromPipelineByPropertyName))
                } | ForEach-Object Name)
            if (-not $missing.Count) { return '' }
            if ($null -eq $reason) { $reason = "misses $(($missing | ForEach-Object { "-$_" }) -join ', ')" }
        }
        $reason
    }

    function script:Get-FenceProblem {
        param([string]$Path, $Fence, [hashtable]$Commands, [hashtable]$Stats)
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput(($Fence.Lines -join "`n"), [ref]$tokens, [ref]$errors)
        foreach ($e in $errors) { "${Path}:$($Fence.Line + $e.Extent.StartLineNumber - 1): PS-PARSE $($e.ErrorId)" }
        if ($errors.Count) { return }
        $assignments = @($ast.FindAll({ param($n)
                    $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))
        foreach ($cmd in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $cmd.GetCommandName()
            $line = $Fence.Line + $cmd.Extent.StartLineNumber - 1
            if ($name -and $name.StartsWith('-')) { "${Path}:${line}: PS-DASH $name"; continue }
            $key = if ($name) { $name -replace '^AzureArcFramework\\', '' }
            if (-not $key -or -not $Commands.ContainsKey($key)) { continue }
            $info = $Commands[$key]
            if ($Stats) { $Stats.Calls++ }
            $named = [System.Collections.Generic.List[string]]::new()
            $positional = 0
            $bindable = $true
            $values = [System.Collections.Generic.List[object]]::new()  # (parameter, constant value or $null)
            $elements = $cmd.CommandElements
            for ($k = 1; $k -lt $elements.Count; $k++) {
                $element = $elements[$k]
                if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    $parameter = Find-Parameter $info $element.ParameterName
                    $valueAst = $element.Argument
                    $isSwitch = $parameter -and $parameter.ParameterType -eq [switch]
                    if (-not $valueAst -and -not $isSwitch -and $k + 1 -lt $elements.Count -and
                        $elements[$k + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                        $k++
                        $valueAst = $elements[$k]
                    }
                    if (-not $parameter) { "${Path}:${line}: PS-PARAM $name has no -$($element.ParameterName)"; continue }
                    $named.Add($parameter.Name)
                    $values.Add(@($parameter, (Get-ConstantText $valueAst)))
                }
                elseif ($element -is [System.Management.Automation.Language.VariableExpressionAst] -and $element.Splatted) {
                    $variable = $element.VariablePath.UserPath
                    $assignment = $assignments | Where-Object {
                        $_.Extent.StartOffset -lt $cmd.Extent.StartOffset -and
                        [string]::Equals($_.Left.VariablePath.UserPath, $variable, [StringComparison]::OrdinalIgnoreCase)
                    } | Sort-Object { $_.Extent.StartOffset } | Select-Object -Last 1
                    $literal = if ($assignment -and $assignment.Right -is [System.Management.Automation.Language.CommandExpressionAst] -and
                        $assignment.Right.Expression -is [System.Management.Automation.Language.HashtableAst]) { $assignment.Right.Expression }
                    if (-not $literal) {
                        "${Path}:${line}: PS-SPLAT $name @$variable has no hashtable literal assigned before it"
                        $bindable = $false
                        continue
                    }
                    foreach ($pair in $literal.KeyValuePairs) {
                        $splatKey = Get-ConstantText $pair.Item1
                        if ($null -eq $splatKey) { $splatKey = $pair.Item1.Extent.Text }
                        $parameter = Find-Parameter $info $splatKey
                        if (-not $parameter) { "${Path}:${line}: PS-SPLAT $name has no -$splatKey (key of @$variable)"; continue }
                        $named.Add($parameter.Name)
                        $values.Add(@($parameter, (Get-ConstantText $pair.Item2)))
                    }
                }
                else { $positional++ }
            }
            foreach ($pair in $values) {
                if ($null -ne $pair[1] -and -not (Test-SetValue $pair[0] $pair[1])) {
                    "${Path}:${line}: PS-SET $name -$($pair[0].Name) rejects '$($pair[1])'"
                }
            }
            if (-not $bindable) { continue }
            $pipeline = $cmd.Parent
            $pipelineInput = $pipeline -is [System.Management.Automation.Language.PipelineAst] -and $pipeline.PipelineElements.IndexOf($cmd) -gt 0
            $reason = Get-BindProblem $info ([string[]]$named) $positional $pipelineInput
            if ($reason) { "${Path}:${line}: PS-BIND $name $reason" }
        }
    }

    function script:Get-DocSurfaceProblem {
        # $Stats, when given, counts the exported calls checked in $Stats.Calls.
        param([string]$Path, [AllowEmptyString()][string]$Text, [hashtable]$Commands, [hashtable]$Stats)
        foreach ($fence in Get-DocFence -Path $Path -Text $Text) {
            if ($fence.Lang -in 'powershell', 'ps1', 'pwsh') { Get-FenceProblem -Path $Path -Fence $fence -Commands $Commands -Stats $Stats }
        }
    }

    function script:Read-EnrolledDoc {
        param([string]$Path)
        [System.IO.File]::ReadAllText([System.IO.Path]::Combine($script:RepoRoot, $Path))
    }

    function script:Get-TrackedScript {
        # Tracked PowerShell files, repository-relative with '/'.
        param([string]$Root)
        @(git -C $Root ls-files -- '*.ps1' '*.psm1' '*.psd1')
    }

    function script:Get-ScriptParseProblem {
        # '<relative path>:<line>: PS-PARSE <ErrorId>' for each parse error of each file under $Root.
        param([string]$Root, [string[]]$RelativePath)
        foreach ($relative in $RelativePath) {
            $tokens = $null; $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile([System.IO.Path]::Combine($Root, $relative), [ref]$tokens, [ref]$errors)
            foreach ($e in $errors) { "${relative}:$($e.Extent.StartLineNumber): PS-PARSE $($e.ErrorId)" }
        }
    }

    function script:Test-DocFixture {
        [CmdletBinding(DefaultParameterSetName = 'ByName')]
        param(
            [Parameter(Mandatory, ParameterSetName = 'ByName')][string]$Name,
            [Parameter(Mandatory, ParameterSetName = 'ById')][int]$Id
        )
    }
    $script:ControlCommands = @{} + $script:Exported
    $script:ControlCommands['Test-DocFixture'] = Microsoft.PowerShell.Core\Get-Command Test-DocFixture
}

Describe 'Docs surface' {
    Context 'controls' {
        It '<Name>' -ForEach $Controls {
            $doc = "``````powershell`n$Fence`n``````"
            $problems = @(Get-DocSurfaceProblem -Path 'control.md' -Text $doc -Commands $script:ControlCommands)
            ($problems -join "`n") | Should -BeExactly ($Expected -join "`n")
        }

        It 'fence-lang-filter' {
            $call = "Test-DeploymentHealth -ServerName 'S' -Bogus 1"
            $doc = @('```bash', $call, '```', '```ps1', $call, '```', '```pwsh', $call, '```', '```PowerShell', $call, '```') -join "`n"
            $problems = @(Get-DocSurfaceProblem -Path 'control.md' -Text $doc -Commands $script:ControlCommands)
            ($problems -join "`n") | Should -BeExactly (@(
                    'control.md:5: PS-PARAM Test-DeploymentHealth has no -Bogus'
                    'control.md:8: PS-PARAM Test-DeploymentHealth has no -Bogus'
                    'control.md:11: PS-PARAM Test-DeploymentHealth has no -Bogus') -join "`n")
        }

        It 'never runs the documented code' {
            # Only a write into TestDrive: a plant that runs fences must never run an exported command.
            $sentinel = Microsoft.PowerShell.Management\Join-Path $TestDrive 'ran.txt'
            $doc = "``````powershell`nSet-Content -LiteralPath '$sentinel' -Value 1`n``````"
            $problems = @(Get-DocSurfaceProblem -Path 'control.md' -Text $doc -Commands $script:ControlCommands)
            ($problems -join "`n") | Should -BeExactly ''
            Microsoft.PowerShell.Management\Test-Path -LiteralPath $sentinel | Should -BeFalse
        }

        It 'every problem kind has a failing control' -ForEach @(@{ Table = $Controls }) {
            $kinds = @($Table.Expected | ForEach-Object { ($_ -split ' ')[1] } | Sort-Object -Unique)
            $kinds | Should -Be @('PS-BIND', 'PS-DASH', 'PS-PARAM', 'PS-PARSE', 'PS-SET', 'PS-SPLAT')
        }
    }

    Context 'fences' {
        It 'reports problems at the doc line' {
            $doc = "# T`n`ntext`n``````powershell`nTest-DeploymentHealth -ServerName 'S' -Bogus 1`n``````"
            $problems = @(Get-DocSurfaceProblem -Path 'x.md' -Text $doc -Commands $script:ControlCommands)
            ($problems -join "`n") | Should -BeExactly 'x.md:5: PS-PARAM Test-DeploymentHealth has no -Bogus'
        }

        It 'refuses an unclosed fence' {
            { Get-DocSurfaceProblem -Path 'x.md' -Text "text`n``````powershell`nTest-DeploymentHealth -ServerName 'S'" -Commands $script:ControlCommands } |
                Should -Throw 'x.md:2: fence never closed'
        }

        It 'refuses a fence opened inside a fence' {
            { Get-DocSurfaceProblem -Path 'x.md' -Text "``````powershell`nx`n``````bash`n``````" -Commands $script:ControlCommands } |
                Should -Throw 'x.md:3: fence opened inside the fence from line 1'
        }
    }

    Context 'enrolled docs' {
        It 'checks exactly the enrolled docs' -ForEach @(@{ Docs = $CheckedDocs }) {
            $Docs | Should -Be @('README.md', 'docs/Installation.md', 'docs/runbooks/Operations-Runbook.md')
        }

        It '<_> has no problems' -ForEach $CheckedDocs {
            $problems = @(Get-DocSurfaceProblem -Path $_ -Text (Read-EnrolledDoc $_) -Commands $script:Exported)
            ($problems -join "`n") | Should -BeExactly ''
        }

        It '<_> has checked calls' -ForEach $CheckedDocs {
            $stats = @{ Calls = 0 }
            $null = Get-DocSurfaceProblem -Path $_ -Text (Read-EnrolledDoc $_) -Commands $script:Exported -Stats $stats
            $stats.Calls | Should -BeGreaterThan 0
        }
    }

    Context 'tracked scripts' {
        It 'enumerates the tracked scripts' {
            $tracked = @(Get-TrackedScript -Root $script:RepoRoot)
            $tracked.Count | Should -BeGreaterThan 150
            $tracked | Should -Contain 'tests/Powershell/unit/Docs.Surface.Tests.ps1'
            $tracked | Should -Contain 'src/Powershell/AzureArcFramework.psm1'
            @($tracked | Where-Object { $_.Contains('\') -or [System.IO.Path]::IsPathRooted($_) }) | Should -HaveCount 0
        }

        It 'reports a parse error with its file and line' {
            Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $TestDrive 'bad.ps1') -Value '"$Computer:"'
            Microsoft.PowerShell.Management\Set-Content -LiteralPath (Microsoft.PowerShell.Management\Join-Path $TestDrive 'good.ps1') -Value '"${Computer}:"'
            $problems = @(Get-ScriptParseProblem -Root $TestDrive -RelativePath 'bad.ps1', 'good.ps1')
            ($problems -join "`n") | Should -BeExactly 'bad.ps1:1: PS-PARSE InvalidVariableReferenceWithDrive'
        }

        It 'every tracked script parses, apart from the known-unparsed list' {
            $tracked = @(Get-TrackedScript -Root $script:RepoRoot | Where-Object { $_ -notin $script:KnownUnparsed })
            $tracked.Count | Should -BeGreaterThan 150
            $problems = @(Get-ScriptParseProblem -Root $script:RepoRoot -RelativePath $tracked)
            ($problems -join "`n") | Should -BeExactly ''
        }

        It 'the known-unparsed scripts parse' -Tag 'KnownDefect' {
            # A count with -Because, not a string comparison: Pester cuts the string excerpt of a -BeExactly message to
            # the console width, and the known-defects.json marker pins the whole problem list.
            $problems = @(Get-ScriptParseProblem -Root $script:RepoRoot -RelativePath $script:KnownUnparsed)
            $problems.Count | Should -Be 0 -Because ($problems -join ' | ')
        }
    }
}

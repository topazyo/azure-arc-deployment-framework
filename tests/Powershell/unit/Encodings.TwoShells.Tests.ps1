# tests/Powershell/unit/Encodings.TwoShells.Tests.ps1
#
# Files are written and read as UTF-8 in Windows PowerShell 5.1 and in PowerShell 7: one child
# process per shell, with the module imported. J rows: Python reads the report files. F rows: list
# fields. L rows: logs. R rows: rule files. A row: the agent's file. W row: the workflow without
# its action stage. D rows: feature definitions. H row: the module-mode test harness. The expected
# values are written in the rows; no row compares one shell with the other. The last Describe
# keeps the rule for new code.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $reports = @(
        @{ Report = 'Diagnostics'; Expected = 'own=1;strings=True;bad=' }
        @{ Report = 'Remediation'; Expected = 'own=4;strings=True;bad=' }
        @{ Report = 'Troubleshooter'; Expected = 'own=5;strings=True;bad=' }
        @{ Report = 'PatternsOne'; Expected = 'own=2;strings=True;bad=;list1,list1,list1,list1,list1' }
        @{ Report = 'PatternsNone'; Expected = 'own=1;strings=True;bad=;list0,list0,list0' }
    )
    $missing = "threw: The property 'propertyName' cannot be found on this object. Verify that the property exists."
    $cases = @(
        @{ Id = 'JDiagnostics'; Title = 'the returned diagnostics keep their dates as DateTime'; Expected = 'DateTime' }
        @{ Id = 'JRemediation'; Title = 'the returned remediation keeps its dates as DateTime'; Expected = 'DateTime' }
        @{ Id = 'JTroubleshooter'; Title = 'the returned session keeps its dates as DateTime'; Expected = 'Completed,DateTime' }
        @{ Id = 'FOne'; Title = 'the five fields are lists for a log with one entry'; Expected = 'error=;list1,list1,list1,list1,list1,TODAY 01:02:03 error: disk TEXT,True,True' }
        @{ Id = 'FNone'; Title = 'the three fields are empty lists for an empty log'; Expected = 'error=;list0,list0,list0' }
        @{ Id = 'FCulture'; Title = 'the day of a distribution does not follow the calendar of the culture'; Expected = '2026-01-02' }
        @{ Id = 'LWriteLog'; Title = 'two Write-Log entries are UTF-8'; Expected = 'utf8,2' }
        @{ Id = 'LNoSink'; Title = 'Write-Log without its sink writes UTF-8'; Expected = 'utf8,1' }
        @{ Id = 'LOld'; Title = 'an ANSI log keeps its bytes and gets a UTF-8 line'; Expected = '99,233;True' }
        @{ Id = 'LRemediation'; Title = 'a remediation log is UTF-8, and the rule it logs matches a non-ASCII ID'; Expected = 'REM_U;utf8,True' }
        @{ Id = 'RPattern'; Title = 'a non-ASCII condition in a rule file matches'; Expected = '1;True' }
        @{ Id = 'AConfig'; Title = 'the text of a file is a plain string in JSON, and an empty file gives null'; Expected = 'String,5;null' }
        @{ Id = 'WFallback'; Title = 'the workflow plans an action for each match without the action stage'
            Expected = 'Completed;error=;I=REM_UNKNOWN:Pattern-based remediation,M=REM_M:D,M=S:Pattern-based remediation;ManualActionRequired,ManualActionRequired,ManualActionRequired' }
        @{ Id = 'DExtract'; Title = 'a date definition without extract gives no feature'; Expected = '1:' }
        @{ Id = 'DNormalization'; Title = 'a number definition without normalization gives the number'; Expected = '1:Feature_Number=5' }
        @{ Id = 'DKeywords'; Title = 'a text definition without keywords gives no feature'; Expected = '1:' }
        @{ Id = 'DVectorization'; Title = 'a text definition without vectorization gives no feature'; Expected = '1:' }
        @{ Id = 'DNumbersOnly'; Title = 'a definition with only numbers is used'; Expected = '1:Feature_Number=5' }
        @{ Id = 'DDatesOnly'; Title = 'a definition with only dates is used'; Expected = '1:Feature_Time_DayOfWeek=5,Feature_Time_HourOfDay=3' }
        @{ Id = 'DArray'; Title = 'a definition in a one-element array is used'; Expected = '1:Feature_Number=5' }
        @{ Id = 'DHashtable'; Title = 'a hashtable without optional fields is used'; Expected = '1:Feature_Number=5' }
        @{ Id = 'DEmpty'; Title = 'a definition with three empty sections gives no features'; Expected = '1:' }
        @{ Id = 'DSections'; Title = 'a definition with none of the three sections is an error'; Expected = 'threw: The FeatureDefinition has none of textProperties, numericalProperties and dateTimeProperties.' }
        @{ Id = 'DNothing'; Title = 'an empty definition is the same error'; Expected = 'threw: The FeatureDefinition has none of textProperties, numericalProperties and dateTimeProperties.' }
        @{ Id = 'DName'; Title = 'a definition without propertyName is still an error'; Expected = $missing }
        @{ Id = 'HHarness'; Title = 'the module-mode harness passes on non-ASCII script text'; Expected = 'Returned,2' }
    )
    $rows = foreach ($case in $cases) { foreach ($shell in $shellCases) { $case + $shell } }
    $reportRows = foreach ($report in $reports) { foreach ($shell in $shellCases) { $report + $shell } }
}

Describe 'Files in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $source = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell'))
        # Never a WindowsApps alias.
        $python = @(Microsoft.PowerShell.Core\Get-Command -Name 'python.exe' -All -CommandType Application -ErrorAction SilentlyContinue |
                Microsoft.PowerShell.Core\Where-Object { $_.Source -notlike '*\WindowsApps\*' })
        if ($python.Count -eq 0) { throw 'These rows need python.exe on PATH (outside WindowsApps).' }
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'encodings')
        $null = [System.IO.Directory]::CreateDirectory($work)

        $scenarios = @'
param([string]$Source, [string]$Work, [string]$Support)
$edition = $PSVersionTable.PSEdition
$Work = [System.IO.Path]::Combine($Work, "cases-$edition")
$env:TEMP = $env:TMP = [System.IO.Path]::Combine($Work, 'temp')
$null = [System.IO.Directory]::CreateDirectory($env:TEMP)
$global:AzureArcFramework_LogPath = [System.IO.Path]::Combine($Work, 'framework.log')
Import-Module ([System.IO.Path]::Combine($Source, 'AzureArcFramework.psd1')) -WarningAction SilentlyContinue
$module = Get-Module AzureArcFramework
$global:Text = "$([char]0x4E2D)$([char]0xE9)"
$plain = [System.Text.UTF8Encoding]::new($false)

# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) $text = try { & $Body } catch { "threw: $($_.Exception.Message)" }; [pscustomobject]@{ Name = $Name; Text = [string]$text } }
function Get-Path { param([string]$Name) [System.IO.Path]::Combine($Work, $Name) }
function Get-Folder { param([string]$Name) $f = Get-Path $Name; $null = [System.IO.Directory]::CreateDirectory($f); $f }

# What a collector returns: text, and times in each form that 5.1 writes: plain, from Get-Date, through a cmdlet, and through remoting.
$global:When = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)
function global:Get-Collected { @{ Success = $true; Text = $global:Text; Times = @{ Utc = $global:When; Local = $global:When.ToLocalTime(); Now = Get-Date; Piped = ($global:When | Microsoft.PowerShell.Utility\Write-Output); Remote = [System.Management.Automation.PSSerializer]::Deserialize([System.Management.Automation.PSSerializer]::Serialize((Get-Date))); Old = [datetime]::new(1960, 1, 2, 3, 4, 5, [DateTimeKind]::Utc); Listed = @($global:When) }
        Literal = '\/Date(5)\/'; Quoted = '"\/Date(5)\/"' } }
& $module {
    foreach ($name in 'Get-SystemState', 'Get-ArcAgentConfig', 'Get-LastHeartbeat', 'Test-ArcConnectivity', 'Get-ProxyConfiguration', 'Test-NetworkPaths', 'Get-ArcAgentLogs', 'Get-SystemLogs', 'Get-SecurityLogs',
        'Test-ConfigurationDrift', 'Test-DeploymentHealth', 'Invoke-ArcTroubleshootingAnalysis') { Set-Item "Function:script:$name" { Get-Collected } }
    function script:Get-RemoteServiceStatus { [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' } }
}
# J: the report files. The test reads them with Python.
Get-Case 'JDiagnostics' { $r = Start-ArcDiagnostics -ServerName 'SRV1' -OutputPath (Get-Folder 'Diagnostics') 6>$null; "$($r.Timestamp.GetType().Name)" }
Get-Case 'JRemediation' { $r = Start-ArcRemediation -AnalysisResults @(@{ Component = 'Other' }) -ServerName 'SRV1' -LogPath (Get-Folder 'Remediation'); "$($r.StartTime.GetType().Name)" }
Get-Case 'JTroubleshooter' { $r = Start-ArcTroubleshooter -ServerName 'SRV1' -OutputPath (Get-Folder 'Troubleshooter') -WarningAction SilentlyContinue 6>$null; "$($r.Status),$($r.StartTime.GetType().Name)" }

# F: list fields.
function Get-Shape { param($Value) if ($null -eq $Value) { 'null' } elseif ($Value -is [array]) { "list$($Value.Count)" } else { 'one' } }
function Get-Fields { param([string]$Name, [string]$Lines, [string]$Folder)
    $log = Get-Path "$Name.log"; [System.IO.File]::WriteAllText($log, $Lines, $plain)
    $r = Invoke-AIPatternAnalysis -LogPath $log -GenerateRecommendations -OutputPath (Get-Folder $Folder) -WarningAction SilentlyContinue 6>$null
    $p = @($r.Patterns)[0]
    "error=$($r.PSObject.Properties['Error'].Value);$(Get-Shape $r.Recommendations),$(Get-Shape $r.Statistics.TimeBasedDistribution),$(Get-Shape $r.Statistics.SeverityDistribution)$(if ($p) { ",$(Get-Shape $p.Samples),$(Get-Shape $p.TimeDistribution),$(@($p.Samples)[0].Message),$(@($p.TimeDistribution)[0].Date -ceq $today),$(@($r.Statistics.TimeBasedDistribution)[0].Date -ceq $today)" })"
}
$today = [datetime]::Now.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
Get-Case 'FOne' { (Get-Fields 'one' "$today 01:02:03 error: disk $global:Text" 'PatternsOne').Replace($today, 'TODAY').Replace($global:Text, 'TEXT') }
Get-Case 'FCulture' { $culture = [cultureinfo]::CurrentCulture; try { [cultureinfo]::CurrentCulture = 'th-TH'; (& $module { Get-TimeDistribution -Errors @([pscustomobject]@{ Timestamp = [datetime]::new(2026, 1, 2) }) }).Date } finally { [cultureinfo]::CurrentCulture = $culture } }
Get-Case 'FNone' { Get-Fields 'none' '' 'PatternsNone' }

# L: logs.
function Test-Log { param([string]$Path) $strict = [System.Text.UTF8Encoding]::new($false, $true); try { $s = $strict.GetString([System.IO.File]::ReadAllBytes($Path)); "utf8,$([regex]::Matches($s, $global:Text).Count)" } catch { 'not utf8' } }
Get-Case 'LWriteLog' { $log = Get-Path 'write.log'; & $module { param($l) Write-Log -Message $global:Text -LogPath $l 6>$null; Write-Log -Message $global:Text -LogPath $l 6>$null } $log; Test-Log $log }
Get-Case 'LNoSink' { $log = Get-Path 'nosink.log'; & $module { param($l) $sink = ${function:Write-LogSink}; Remove-Item Function:\Write-LogSink; Write-Log -Message $global:Text -LogPath $l 6>$null; Set-Item Function:script:Write-LogSink $sink } $log; Test-Log $log }
Get-Case 'LOld' { $log = Get-Path 'old.log'; [System.IO.File]::WriteAllBytes($log, [byte[]](0x63, 0xE9, 0x0D, 0x0A)); & $module { param($l) Write-Log -Message $global:Text -LogPath $l 6>$null } $log
    $b = [System.IO.File]::ReadAllBytes($log); "$($b[0]),$($b[1]);$($plain.GetString($b, 4, $b.Length - 4).Contains($global:Text))" }

# R: rule files in UTF-8 without a BOM.
$patterns = Get-Path 'patterns.json'
[System.IO.File]::WriteAllText($patterns, "{`"issuePatterns`":[{`"IssueId`":`"U`",`"Severity`":`"Low`",`"Description`":`"$global:Text`",`"DataSignatures`":[{`"Property`":`"Message`",`"Operator`":`"Contains`",`"Value`":`"$global:Text`"}]}]}", $plain)
function Use-Stage { param([string]$File, [hashtable]$Call) $name = [System.IO.Path]::GetFileNameWithoutExtension($File); & $module { param($f, $n, $c) . $f; & $n @c } ([System.IO.Path]::Combine($Source, $File)) $name $Call }
$item = [pscustomobject]@{ Message = "x $global:Text y" }
Get-Case 'RPattern' { $m = @(Use-Stage 'remediation/Find-IssuePatterns.ps1' @{ InputData = @($item); IssuePatternDefinitionsPath = $patterns; LogPath = (Get-Path 'find.log') }); "$($m.Count);$($m.MatchedIssueDescription -ceq $global:Text)" }
$rules = Get-Path 'rules.json'
[System.IO.File]::WriteAllText($rules, "{`"remediationRules`":[{`"AppliesToId`":`"$global:Text`",`"RemediationActionId`":`"REM_U`",`"Title`":`"t`"}]}", $plain)
Get-Case 'LRemediation' { $log = Get-Path 'action.log'; $a = Use-Stage 'remediation/Get-RemediationAction.ps1' @{ InputObject = @($global:Text, "no rule $global:Text"); RemediationRulesPath = $rules; LogPath = $log }; "$(@($a.SuggestedActions | ForEach-Object { $_.RemediationActionId }) -join ',');$((Test-Log $log) -replace ',[1-9]\d*$', ',True')" }

# W: the fallback for a missing Get-RemediationAction.ps1.
$stage = Get-Path 'Find-IssuePatterns.ps1'
[System.IO.File]::WriteAllText($stage, 'function Find-IssuePatterns { param($InputData, $LogPath) [pscustomobject]@{ IssueId = ''I'' }; [pscustomobject]@{ MatchedIssueId = ''M''; MatchedIssueDescription = ''D''; PatternSeverity = ''High'' }; [pscustomobject]@{ SuggestedRemediationId = ''S''; MatchedIssueId = ''M'' } }')
Get-Case 'WFallback' {
    $r = Start-AIRemediationWorkflow -InputData @([pscustomobject]@{ Source = 'app' }) -RemediationMode Automatic -FindIssuePatternsPath $stage -GetRemediationActionPath (Get-Path 'missing.ps1') -LogPath (Get-Path 'workflow.log') -WarningAction SilentlyContinue 6>$null
    "$($r.OverallStatus);error=$($r.PSObject.Properties['Error'].Value);$(@($r.RemediationsAttempted | ForEach-Object { "$($_.RecommendationId)=$($_.RemediationActionId):$($_.RecommendationTitle)" }) -join ',');$(@($r.RemediationResults | ForEach-Object { $_.Status }) -join ',')"
}

# D: feature definitions that leave out optional fields.
$data = [pscustomobject]@{ Text = 'error'; Number = 5; Time = '2026-01-02T03:04:05' }
function Get-Feature { param($Definition) $r = @(Use-Stage 'AI/ConvertTo-AIFeatures.ps1' @{ InputData = @($data); FeatureDefinition = $Definition; LogPath = (Get-Path 'features.log') }); "$($r.Count):$(@($r[0].PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',')" }
$all = '"textProperties":[TEXT],"numericalProperties":[NUMBER],"dateTimeProperties":[DATE]'
foreach ($case in @(
        @{ N = 'DExtract'; J = $all.Replace('DATE', '{"propertyName":"Time"}') }
        @{ N = 'DNormalization'; J = $all.Replace('NUMBER', '{"propertyName":"Number"}') }
        @{ N = 'DKeywords'; J = $all.Replace('TEXT', '{"propertyName":"Text","vectorization":"KeywordCount"}') }
        @{ N = 'DVectorization'; J = $all.Replace('TEXT', '{"propertyName":"Text","keywords":["error"]}') }
        @{ N = 'DNumbersOnly'; J = '"numericalProperties":[{"propertyName":"Number","normalization":"None"}]' }
        @{ N = 'DDatesOnly'; J = '"dateTimeProperties":[{"propertyName":"Time","extract":["DayOfWeek","HourOfDay"]}]' }
        @{ N = 'DEmpty'; J = $all }
        @{ N = 'DSections'; J = '"rules":[]' }
        @{ N = 'DNothing'; J = '' }
        @{ N = 'DName'; J = $all.Replace('TEXT', '{"vectorization":"KeywordCount"}') })) {
    $definition = Get-Path "$($case.N).json"; [System.IO.File]::WriteAllText($definition, "{$($case.J -creplace 'TEXT|NUMBER|DATE')}", $plain)
    Get-Case $case.N { Get-Feature $definition }
}
$definition = Get-Path 'DArray.json'; [System.IO.File]::WriteAllText($definition, '[{"textProperties":[],"numericalProperties":[{"propertyName":"Number"}],"dateTimeProperties":[]}]', $plain)
Get-Case 'DArray' { Get-Feature $definition }
Get-Case 'DHashtable' { Get-Feature @{ numericalProperties = @(@{ propertyName = 'Number' }) } }

# H: the harness that other test files use.
Get-Case 'HHarness' { . ([System.IO.Path]::Combine($Support, 'Import-FrameworkModule.ps1')); $r = Invoke-InFramework -ScriptText "'$global:Text'.Length" -WorkingDirectory (Get-Folder 'harness') -TimeoutSeconds 120; "$($r.Outcome),$($r.Output)" }

# A: the agent's file. The stub only redirects the share path.
$agent = Get-Path 'agent.json'; $empty = Get-Path 'empty.json'
[System.IO.File]::WriteAllText($agent, '{ }', $plain); [System.IO.File]::WriteAllText($empty, '', $plain)
Get-Case 'AConfig' {
    Import-Module ([System.IO.Path]::Combine($Source, 'AzureArcFramework.psd1')) -Force -WarningAction SilentlyContinue
    function global:Test-Path { [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [string]$LiteralPath, [string]$PathType = 'Any') if ("$Path".StartsWith('\\')) { return $Path -match '(agentconfig\.json|Machine Agent)\z' }; Microsoft.PowerShell.Management\Test-Path @PSBoundParameters }
    function global:Test-Connection { $true }
    function global:Get-Content { [CmdletBinding()] param([Parameter(Position = 0)][string]$Path, [switch]$Raw, $Encoding) $PSBoundParameters['Path'] = $global:AgentFile; Microsoft.PowerShell.Management\Get-Content @PSBoundParameters }
    & (Get-Module AzureArcFramework) { function script:Get-RemoteServiceStatus { [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic'; DisplayName = 'x' } } }
    $out = foreach ($global:AgentFile in $agent, $empty) { $r = & (Get-Module AzureArcFramework) { Get-ArcAgentConfig -ServerName 'SRV1' -IncludeSecrets }
        $v = $r.ConfigFiles['AgentConfig']; if ($null -eq $v) { 'null' } else { "$($v.GetType().Name),$((ConvertTo-Json -InputObject $v -Depth 3).Length)" } }
    Remove-Item Function:\Test-Path, Function:\Get-Content, Function:\Test-Connection
    $out -join ';'
}
'@
        $reader = @'
# Reads each report as a consumer does, and checks its dates by their form.
import datetime, glob, json, os, re, sys
ISO = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)?")
OTHER = re.compile(r"/Date\(|\b\d{1,2}[/.]\d{1,2}[/.]\d{4}\b")
FIXED = {"Utc": "2026-01-02T03:04:05+00:00", "Local": "2026-01-02T03:04:05+00:00", "Piped": "2026-01-02T03:04:05+00:00", "Listed": "2026-01-02T03:04:05+00:00", "Old": "1960-01-02T03:04:05+00:00"}
STRINGS = {"Literal": "\\/Date(5)\\/", "Quoted": '"\\/Date(5)\\/"'}

def walk(key, value, out):
    if isinstance(value, dict):
        if "DateTime" in value:
            out["bad"].append(key)
            return
        out["collected"] += "Times" in value
        for name, item in value.items():
            walk(name, item, out)
    elif isinstance(value, list):
        for item in value:
            walk(key, item, out)
    elif isinstance(value, str):
        if key in STRINGS or key == "Text":
            out["strings"] += value == STRINGS.get(key, "\u4e2d\xe9")
        elif ISO.fullmatch(value):
            out["dates"] += 1
            right = key not in FIXED or datetime.datetime.fromisoformat(value) == datetime.datetime.fromisoformat(FIXED[key])
            if not right or (key == "Local" and value.endswith("Z")):
                out["bad"].append(key)
        elif OTHER.search(value):
            out["bad"].append(key)

def shape(value):
    return f"list{len(value)}" if isinstance(value, list) else type(value).__name__

result = {}
for path in glob.glob(os.path.join(sys.argv[1], "cases-*", "*", "*.json")):
    folder = os.path.dirname(path)
    name = os.path.basename(os.path.dirname(folder))[6:] + " " + os.path.basename(folder)
    try:
        with open(path, encoding="utf-8-sig") as file:
            data = json.load(file)
    except ValueError as error:
        result[name] = type(error).__name__
        continue
    out = {"bad": [], "collected": 0, "strings": 0, "dates": 0}
    walk("", data, out)
    # Each collector's result has seven dates and three strings.
    text = f"own={out['dates'] - 7 * out['collected']};strings={out['strings'] == 3 * out['collected']};bad={','.join(sorted(set(out['bad'])))}"
    if "Patterns" in data:
        statistics = data["Statistics"]
        lists = [data["Recommendations"], statistics["TimeBasedDistribution"], statistics["SeverityDistribution"]]
        lists += [item for pattern in data["Patterns"] for item in (pattern["Samples"], pattern["TimeDistribution"])]
        text += ";" + ",".join(shape(item) for item in lists)
    result[name] = text
print(json.dumps(result))
'@
        $scenarioPath = [System.IO.Path]::Combine($work, 'scenarios.ps1')
        [System.IO.File]::WriteAllText($scenarioPath, $scenarios)
        $script:Runs = @{}
        foreach ($run in (Invoke-InBothShells -ScriptPath $scenarioPath -WorkingDirectory $work -TimeoutSeconds 300 -Argument @{
                    Source = $source; Work = $work; Support = [System.IO.Path]::Combine($PSScriptRoot, '..', '_support') })) { $script:Runs[$run.Shell] = $run }
        $readerPath = [System.IO.Path]::Combine($work, 'reports.py')
        [System.IO.File]::WriteAllText($readerPath, $reader)
        $script:Reports = [string](& $python[0].Source -I $readerPath $work) | Microsoft.PowerShell.Utility\ConvertFrom-Json
    }

    It '<Id> <Title> in <Edition>' -ForEach $rows {
        $run = $script:Runs[$Edition]
        $run.Edition | Should -BeExactly $Edition
        ([string]$run.Version -split '\.')[0] | Should -BeExactly $Major
        $found = @($run.Result | Microsoft.PowerShell.Core\Where-Object { $_.Name -ceq $Id })
        $found.Count | Should -Be 1 -Because "the child saves every case (TimedOut=$($run.TimedOut) ExitCode=$($run.ExitCode)) $($run.Error)"
        $found[0].Text | Should -BeExactly $Expected
    }

    It 'J Python reads the <Report> report as UTF-8, with ISO 8601 dates, in <Edition>' -ForEach $reportRows {
        $script:Runs[$Edition].Edition | Should -BeExactly $Edition
        $script:Reports."$Edition $Report" | Should -BeExactly $Expected
    }
}

Describe 'Text files name their encoding' {
    BeforeAll {
        $script:Root = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..'))

        # Each read or write of a text file without -Encoding UTF8. Splatted parameters are not followed, so a splat counts as one.
        function Get-CallWithoutUtf8 {
            param([string]$Text)
            $tokens = $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
            if ($errors.Count) { return "does not parse: $($errors[0].Message)" }
            $names = 'Out-File', 'Set-Content', 'Add-Content', 'Get-Content', 'sc', 'ac', 'gc', 'cat', 'type'
            foreach ($node in $ast.FindAll({ $true }, $true)) {
                if ($node -is [System.Management.Automation.Language.CommandAst]) {
                    if ($names -notcontains ([string]$node.GetCommandName() -split '\\')[-1]) { continue }
                    $elements = $node.CommandElements
                    $value = for ($i = 0; $i -lt $elements.Count; $i++) {
                        if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -like 'Enc*') {
                            if ($elements[$i].Argument) { $elements[$i].Argument.Extent.Text } elseif ($i + 1 -lt $elements.Count) { $elements[$i + 1].Extent.Text }
                        }
                    }
                    if ($value -ne 'UTF8') { $node.Extent.Text }
                }
                elseif ($node -is [System.Management.Automation.Language.FileRedirectionAst] -and $node.Location.Extent.Text -ne '$null') { $node.Extent.Text }
            }
        }
    }

    It 'E1 in src, scripts and the installers, except the error stream of Python and the profile of the user' {
        $files = @(foreach ($folder in 'src', 'scripts') {
                foreach ($pattern in '*.ps1', '*.psm1') { [System.IO.Directory]::GetFiles([System.IO.Path]::Combine($script:Root, $folder), $pattern, 'AllDirectories') }
            }) + @('install.ps1', 'uninstall.ps1' | Microsoft.PowerShell.Core\ForEach-Object { [System.IO.Path]::Combine($script:Root, $_) })
        $files.Count | Should -BeGreaterThan 40
        $found = foreach ($file in $files) {
            $name = $file.Substring($script:Root.TrimEnd('\').Length + 1).Replace('\', '/')
            foreach ($call in (Get-CallWithoutUtf8 ([System.IO.File]::ReadAllText($file)))) { "$name $call" }
        }
        # The profile keeps the encoding it has. Python can write its error stream in the ANSI code page, which 5.1 reads without -Encoding.
        $exceptions = @(
            'scripts/Initialize-DevEnvironment.ps1 Get-Content -LiteralPath $ProfilePath -Raw -Encoding $readEncoding -ErrorAction Stop'
            'scripts/Initialize-DevEnvironment.ps1 Set-Content -LiteralPath $ProfilePath -Value $updatedContent -Encoding $writeEncoding -ErrorAction Stop'
            'src/Powershell/AI/Get-PredictiveInsights.ps1 Get-Content -LiteralPath $stdErrFile -Raw -ErrorAction SilentlyContinue'
            'src/Powershell/AI/Start-AIRemediationWorkflow.ps1 Get-Content -Path $stdErrPath -ErrorAction SilentlyContinue'
        )
        (@($found) | Microsoft.PowerShell.Utility\Sort-Object) -join "`n" | Should -BeExactly ($exceptions -join "`n")
    }

    It 'E2 the check finds each form of such a call' {
        $text = @(
            'Get-Content a -Encoding UTF8'
            'Get-Content a -Encoding:UTF8 -Raw'
            '$x > $null'
            'Get-Content a -Encoding Default'
            'Get-Content a'
            'if ($x) { ''x'' | Out-File a }'
            'Microsoft.PowerShell.Management\Set-Content a b'
            'Add-Content @call'
            'gc a'
            '$x > a'
        ) -join "`n"
        @(Get-CallWithoutUtf8 $text) -join '|' | Should -BeExactly 'Get-Content a -Encoding Default|Get-Content a|Out-File a|Microsoft.PowerShell.Management\Set-Content a b|Add-Content @call|gc a|> a'
    }
}

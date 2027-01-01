# tests/Powershell/unit/SecretNames.TwoShells.Tests.ps1
#
# ConvertTo-RedactedArcConfig in Windows PowerShell 5.1 and in PowerShell 7: which
# names it takes as secret in three cultures, and what it does with dictionaries.
# Each culture has a child process of its own, because PowerShell can keep a
# compiled -match pattern with the culture of its first use. Dictionaries have
# children of their own with a time limit: without the dictionary branch the call
# does not return. All values are made up.

BeforeDiscovery {
    $shellCases = @(
        @{ Edition = 'Desktop'; Major = '5' }
        @{ Edition = 'Core'; Major = '7' }
    )
    $nameCases = foreach ($culture in 'en-US', 'tr-TR', 'az-Latn-AZ') { foreach ($shell in $shellCases) { $shell + @{ Culture = $culture } } }
}

Describe 'Secret names in both shells' {
    BeforeAll {
        . ([System.IO.Path]::Combine($PSScriptRoot, '..', '_support', 'Invoke-InBothShells.ps1'))
        $powershell = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'src', 'Powershell'))
        $script:ConfigFile = [System.IO.Path]::Combine($powershell, 'core', 'Get-ArcAgentConfig.ps1')
        $script:WorkflowFile = [System.IO.Path]::Combine($powershell, 'AI', 'Start-AIRemediationWorkflow.ps1')
        $work = [System.IO.Path]::Combine([string]$TestDrive, 'names')
        $null = [System.IO.Directory]::CreateDirectory($work)

        # One text: the names whose value is not replaced. A dot-sourced file, not the module, keeps the child short.
        $namesPath = [System.IO.Path]::Combine($work, 'names.ps1')
        [System.IO.File]::WriteAllText($namesPath, @'
param([string]$File, [string]$Culture, [string]$Shape)
Set-StrictMode -Version Latest
. $File
[System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]$Culture
$names = [ordered]@{}
foreach ($word in 'key', 'secret', 'password', 'passphrase', 'pwd', 'credential', 'creds', 'token', 'bearer', 'authorization', 'assertion',
    'connectionstring', 'certificate', 'signature', 'protectedsettings', 'sasuri', 'sasurl') { $names[$word.ToUpperInvariant()] = $word.ToUpperInvariant() }
$names['dotted capital'] = "CREDENT$([char]0x130)AL"
$names['dotless small'] = "credent$([char]0x131)al"
$names['Kelvin sign'] = "to$([char]0x212A)en"
$names['Region'] = 'Region'
$shown = foreach ($label in $names.Keys) {
    $name = $names[$label]
    $value = if ($Shape -eq 'object') { [pscustomobject]@{ $name = 'PLANT' } } else { @{ $name = 'PLANT' } }
    $result = ConvertTo-RedactedArcConfig -InputObject $value
    $text = if ($Shape -eq 'object') { $result.PSObject.Properties[$name].Value } else { $result[$name] }
    if ($text -cne '*** REDACTED ***') { "$label=$text" }
}
"culture=$([cultureinfo]::CurrentCulture.Name);tested=$($names.Count);shown=$($shown -join ',')"
'@)

        $dictionaryPath = [System.IO.Path]::Combine($work, 'dictionaries.ps1')
        [System.IO.File]::WriteAllText($dictionaryPath, @'
param([string]$File)
Set-StrictMode -Version Latest
. $File
# A throw becomes the text, so that it fails its own row only.
function Get-Case { param([string]$Name, [scriptblock]$Body) $text = try { [string](& $Body) } catch { "threw: $($_.Exception.Message)" }; [pscustomobject]@{ Name = $Name; Text = $text } }
function Get-Entry { param($Dictionary) (@($Dictionary.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" } | Sort-Object) -join ',') }

Get-Case 'top' { $in = @{ workspaceKey = 'PLANT'; region = 'plain'; port = 7; none = $null }; $r = ConvertTo-RedactedArcConfig -InputObject $in; "$(Get-Entry $r);same=$([object]::ReferenceEquals($in, $r))" }
Get-Case 'in a dictionary' { $r = ConvertTo-RedactedArcConfig -InputObject @{ outer = @{ inner = @{ token = 'PLANT'; region = 'plain' } }; secret = @{ region = 'PLANT' } }; "$(Get-Entry $r['outer']['inner'])|$($r['secret'])" }
Get-Case 'in an object' { $r = ConvertTo-RedactedArcConfig -InputObject ([pscustomobject]@{ outer = @{ token = 'PLANT'; region = 'plain' } }); Get-Entry $r.outer }
Get-Case 'in an array' { $r = ConvertTo-RedactedArcConfig -InputObject @(@{ token = 'PLANT'; region = 'plain' }, 2); "$(Get-Entry $r[0])|$($r[1])" }
Get-Case 'holds an object' { $r = ConvertTo-RedactedArcConfig -InputObject @{ outer = [pscustomobject]@{ token = 'PLANT'; region = 'plain' } }; "$($r['outer'].token)|$($r['outer'].region)" }
Get-Case 'holds an array' { $r = ConvertTo-RedactedArcConfig -InputObject @{ list = @([pscustomobject]@{ token = 'PLANT' }) }; "array=$($r['list'] -is [array]);$($r['list'][0].token)" }
Get-Case 'Keys' { $r = ConvertTo-RedactedArcConfig -InputObject @{ Keys = 'region'; token = 'PLANT' }; $r['token'] }
Get-Case 'proxy' {
    $r = ConvertTo-RedactedArcConfig -InputObject @{ httpProxy = @{ address = 'fakeuser:fakeone@proxy.test:8080' }; proxyServer = 'fakeuser:fakeone@proxy.test:8080'; contact = 'someone@contoso.test'; url = 'https://fakeuser:fakeone@host.test/a' }
    "$($r['httpProxy']['address'])|$($r['proxyServer'])|$($r['contact'])|$($r['url'])"
}
Get-Case 'number' { $in = [ordered]@{}; $in.Add('a', 'plain'); $in.Add([object]0, @{ token = 'PLANT' }); $r = ConvertTo-RedactedArcConfig -InputObject $in; "$($r['a'])|$($r[[object]0]['token'])" }
Get-Case 'generic' { $in = New-Object 'System.Collections.Generic.Dictionary[string,object]'; $in['token'] = 'PLANT'; $in['region'] = 'plain'; Get-Entry (ConvertTo-RedactedArcConfig -InputObject $in) }
Get-Case 'read-only' { $in = New-Object 'System.Collections.Generic.Dictionary[string,object]'; $in['token'] = 'PLANT'; ConvertTo-RedactedArcConfig -InputObject (New-Object 'System.Collections.ObjectModel.ReadOnlyDictionary[string,object]' $in) }
Get-Case 'typed' { $in = New-Object 'System.Collections.Generic.Dictionary[string,int]'; $in['token'] = 123456; ConvertTo-RedactedArcConfig -InputObject $in }
Get-Case 'empty name' { $r = ConvertTo-RedactedArcConfig -InputObject @{ '' = @{ token = 'PLANT' }; region = 'plain' }; "$($r['']['token'])|$($r['region'])" }
Get-Case 'empty' { $r = ConvertTo-RedactedArcConfig -InputObject @{}; "$($r.GetType().Name) $($r.Count)" }
'@)

        $script:Names = @{}
        foreach ($culture in 'en-US', 'tr-TR', 'az-Latn-AZ') {
            # Objects first: their longer limit covers the first, slow start of each shell.
            foreach ($shape in 'object', 'dictionary') {
                $limit = if ($shape -eq 'object') { 120 } else { 30 }
                foreach ($run in (Invoke-InBothShells -ScriptPath $namesPath -WorkingDirectory $work -TimeoutSeconds $limit -Argument @{ File = $script:ConfigFile; Culture = $culture; Shape = $shape })) {
                    $script:Names["$shape $culture $($run.Shell)"] = $run
                }
            }
        }
        $script:Dictionaries = @{}
        foreach ($run in (Invoke-InBothShells -ScriptPath $dictionaryPath -WorkingDirectory $work -TimeoutSeconds 30 -Argument @{ File = $script:ConfigFile })) { $script:Dictionaries[$run.Shell] = $run }

        # Fails the row unless the child reported the shell the row names.
        function Assert-Shell {
            param($Run, [string]$Edition, [string]$Major)
            $Run.Edition | Should -BeExactly $Edition
            ([string]$Run.Version -split '\.')[0] | Should -BeExactly $Major
            $Run.ExitCode | Should -Be 0 -Because "the child ends by itself (TimedOut=$($Run.TimedOut)) $($Run.Error)"
        }
        function Get-Text {
            param([string]$Edition, [string]$Major, [string]$Name)
            $run = $script:Dictionaries[$Edition]
            Assert-Shell $run $Edition $Major
            $cases = @($run.Result | Where-Object { $_.Name -ceq $Name })
            $cases.Count | Should -Be 1
            $cases[0].Text
        }
        # The words between the quotes after the variable, from the source text.
        function Get-Word {
            param([string]$Path, [string]$Variable)
            $found = @([regex]::Matches([System.IO.File]::ReadAllText($Path), [regex]::Escape($Variable) + " = '([a-z|]+)'"))
            $found.Count | Should -Be 1
            $found[0].Groups[1].Value -split '\|'
        }
        $script:Redacted = '*** REDACTED ***'
    }

    It 'N1 an object shows no value of a secret name under <Culture> in <Edition>' -ForEach $nameCases {
        $run = $script:Names["object $Culture $Edition"]
        Assert-Shell $run $Edition $Major
        $run.Result -join '~' | Should -BeExactly "culture=$Culture;tested=21;shown=Region=PLANT"
    }

    It 'N2 a dictionary shows no value of a secret name under <Culture> in <Edition>' -ForEach $nameCases {
        $run = $script:Names["dictionary $Culture $Edition"]
        Assert-Shell $run $Edition $Major
        $run.Result -join '~' | Should -BeExactly "culture=$Culture;tested=21;shown=Region=PLANT"
    }

    It 'N3 the question of the workflow has the same secret words, without certificate' {
        $config = Get-Word $script:ConfigFile '$secretNamePattern'
        $workflow = Get-Word $script:WorkflowFile '$secretName'
        $workflow | Should -Not -Contain 'certificate'
        (@($workflow) + 'certificate' | Sort-Object) -join '|' | Should -BeExactly ((@($config) | Sort-Object) -join '|')
    }

    It 'D1 a dictionary is changed in place, and its plain entries stay in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'top' | Should -BeExactly "none=,port=7,region=plain,workspaceKey=$($script:Redacted);same=True"
    }

    It 'D2 a dictionary is redacted at any depth in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'in a dictionary' | Should -BeExactly "region=plain,token=$($script:Redacted)|$($script:Redacted)"
        Get-Text $Edition $Major 'in an object' | Should -BeExactly "region=plain,token=$($script:Redacted)"
        Get-Text $Edition $Major 'in an array' | Should -BeExactly "region=plain,token=$($script:Redacted)|2"
    }

    It 'D3 the objects and arrays in a dictionary are redacted in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'holds an object' | Should -BeExactly "$($script:Redacted)|plain"
        Get-Text $Edition $Major 'holds an array' | Should -BeExactly "array=True;$($script:Redacted)"
    }

    It 'D4 an entry named Keys does not hide the other entries in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'Keys' | Should -BeExactly $script:Redacted
    }

    It 'D5 a proxy value in a dictionary holds no credentials in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'proxy' | Should -BeExactly '<redacted>@proxy.test:8080|<redacted>@proxy.test:8080|someone@contoso.test|https://<redacted>@host.test/a'
    }

    It 'D6 an ordered dictionary with a number as key is changed by key, not by position, in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'number' | Should -BeExactly "plain|$($script:Redacted)"
    }

    It 'D7 a generic dictionary is redacted, and one that cannot be changed is replaced whole in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'generic' | Should -BeExactly "region=plain,token=$($script:Redacted)"
        Get-Text $Edition $Major 'read-only' | Should -BeExactly $script:Redacted
        Get-Text $Edition $Major 'typed' | Should -BeExactly $script:Redacted
    }

    It 'D8 an empty dictionary stays one in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'empty' | Should -BeExactly 'Hashtable 0'
    }

    It 'D9 an entry with an empty name is redacted too in <Edition>' -ForEach $shellCases {
        Get-Text $Edition $Major 'empty name' | Should -BeExactly "$($script:Redacted)|plain"
    }
}

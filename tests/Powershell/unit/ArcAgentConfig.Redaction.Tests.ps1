# Get-ArcAgentConfig must not return raw agent configuration text or secret-named parsed values
# unless -IncludeSecrets is passed (AR-56, PR-36). Callers embed the whole result in diagnostics
# output (Start-ArcDiagnostics, Test-DeploymentValidation), so the default result is searched
# whole for a per-run sentinel planted in every config file.
#
# The module resolves a shadow Get-ArcAgentConfig until PR-38, so this file dot-sources the live
# definition directly. Every read is mocked and the server name is under .invalid: nothing here
# touches the network.
Describe 'Get-ArcAgentConfig secret redaction (AR-56)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\core\Get-ArcAgentConfig.ps1')
        . (Join-Path $PSScriptRoot '..\..\..\src\Powershell\utils\Get-RemoteServiceStatus.ps1')
        # The services are absent: their state is not what this file tests.
        Mock Get-RemoteServiceStatus { $null }

        $script:Redacted = '*** REDACTED ***'
        $script:Sentinel = 'SNTL' + [guid]::NewGuid().ToString('N')
        $s = $script:Sentinel
        $configDir = '\\TEST-SRV.invalid\c$\Program Files\Azure Connected Machine Agent\config'
        $script:AgentConfigPath = "$configDir\agentconfig.json"

        # One value per secret-name pattern member; each name contains exactly one member.
        # Keep this list identical to the -ForEach rows below.
        $members = [ordered]@{}
        foreach ($name in 'apiKey', 'clientSecret', 'adminPassword', 'passphrase', 'dbPwd',
            'credentials', 'creds', 'accessToken', 'bearer', 'authorization', 'clientAssertion',
            'connectionString', 'certificate', 'sharedAccessSignature', 'protectedSettings', 'sasUri', 'sasUrl') {
            $members[$name] = "$s-m-$($name.ToLowerInvariant())"
        }

        $script:ConfigText = @{
            "$configDir\agentconfig.json" = ([ordered]@{
                    resourceId = '/subscriptions/sub-1/resourceGroups/rg-1/providers/Microsoft.HybridCompute/machines/srv'
                    tenantId = 'tenant-1'
                    authentication = [ordered]@{ clientSecret = "$s-auth" }
                    extra = [ordered]@{ apiKey = "$s-extra" }
                } | ConvertTo-Json -Depth 10 -Compress)
            # The word Error in the text: the old code skipped parsing such a file.
            "$configDir\gc_agent_config.json" = '{"lastError":"none","mode":"monitor"}'
            "$configDir\extensionconfig.json" = ([ordered]@{ members = $members; plainValue = 'visible' } |
                ConvertTo-Json -Depth 10 -Compress)
            "$configDir\identityconfig.json" = ([ordered]@{
                    msi = [ordered]@{ credentials = [ordered]@{ inner = "$s-subtree" } }
                    list = @([ordered]@{ accessToken = "$s-array" }, 1, 'plain')
                    one = @([ordered]@{ name = 'only' })
                } | ConvertTo-Json -Depth 10 -Compress)
            # Malformed: PowerShell 7's parser message quotes the property path, here the sentinel
            # (Windows PowerShell 5.1 quotes the offending token instead).
            "$configDir\state" = "{`"a`":{`"$s-parse`":}}"
        }

        Mock Test-Connection { $true }
        Mock Test-Path { $true }
        Mock Get-Item { [PSCustomObject]@{ LastWriteTime = [datetime]'2026-01-01' } }
        Mock Get-Content {
            $key = @($Path)[0]
            if (-not $script:ConfigText.ContainsKey($key)) { throw "Unexpected read in test: $key" }
            $script:ConfigText[$key]
        }

        $script:Result = Get-ArcAgentConfig -ServerName 'TEST-SRV.invalid'
        $script:Json = $script:Result | ConvertTo-Json -Depth 50
    }

    Context 'default output' {
        It 'keeps no sentinel anywhere in the returned object' {
            $script:Result.Error | Should -BeNullOrEmpty
            $script:Json | Should -Not -Match $script:Sentinel
        }

        It 'replaces raw file text with path, length and SHA-256' {
            $raw = $script:ConfigText[$script:AgentConfigPath]
            $stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($raw))
            $expectedHash = (Microsoft.PowerShell.Utility\Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant()

            $entry = $script:Result.ConfigFiles.AgentConfig
            $entry | Should -BeOfType [System.Collections.IDictionary]
            $entry.Path | Should -BeExactly $script:AgentConfigPath
            $entry.Length | Should -Be $raw.Length
            $entry.ContentSha256 | Should -BeExactly $expectedHash
            foreach ($value in $script:Result.ConfigFiles.Values) {
                $value | Should -BeOfType [System.Collections.IDictionary]
            }
        }

        It 'parses every file that was read, even one whose text contains the word Error' {
            $script:Result.ParsedConfig.GuestConfig.mode | Should -BeExactly 'monitor'
        }

        It 'resolves KeyInfo from the parsed AgentConfig' {
            $script:Result.KeyInfo.SubscriptionId | Should -BeExactly 'sub-1'
            $script:Result.KeyInfo.ResourceGroup | Should -BeExactly 'rg-1'
            $script:Result.KeyInfo.TenantId | Should -BeExactly 'tenant-1'
        }

        It 'redacts the AgentConfig authentication secret' {
            $script:Result.ParsedConfig.AgentConfig.authentication.clientSecret | Should -BeExactly $script:Redacted
            $script:Json | Should -Not -Match "$($script:Sentinel)-auth"
        }

        It 'redacts a secret-named value outside authentication in AgentConfig' {
            $script:Result.ParsedConfig.AgentConfig.extra.apiKey | Should -BeExactly $script:Redacted
            $script:Json | Should -Not -Match "$($script:Sentinel)-extra"
        }

        It 'redacts a value named <Name> in another config file' -ForEach @(
            @{ Name = 'apiKey' }
            @{ Name = 'clientSecret' }
            @{ Name = 'adminPassword' }
            @{ Name = 'passphrase' }
            @{ Name = 'dbPwd' }
            @{ Name = 'credentials' }
            @{ Name = 'creds' }
            @{ Name = 'accessToken' }
            @{ Name = 'bearer' }
            @{ Name = 'authorization' }
            @{ Name = 'clientAssertion' }
            @{ Name = 'connectionString' }
            @{ Name = 'certificate' }
            @{ Name = 'sharedAccessSignature' }
            @{ Name = 'protectedSettings' }
            @{ Name = 'sasUri' }
            @{ Name = 'sasUrl' }
        ) {
            $script:Result.ParsedConfig.ExtensionConfig.members.$Name | Should -BeExactly $script:Redacted
            $script:Json | Should -Not -Match "$($script:Sentinel)-m-$($Name.ToLowerInvariant())"
        }

        It 'keeps values under names that are not secret-bearing' {
            $script:Result.ParsedConfig.ExtensionConfig.plainValue | Should -BeExactly 'visible'
        }

        It 'redacts secret-named values inside array elements' {
            $list = $script:Result.ParsedConfig.IdentityConfig.list
            $list[0].accessToken | Should -BeExactly $script:Redacted
            $list[1] | Should -Be 1
            $list[2] | Should -BeExactly 'plain'
            $script:Json | Should -Not -Match "$($script:Sentinel)-array"
        }

        It 'keeps a one-element array an array' {
            $one = $script:Result.ParsedConfig.IdentityConfig.one
            ($one -is [System.Array]) | Should -BeTrue
            $one.Count | Should -Be 1
            $one[0].name | Should -BeExactly 'only'
        }

        It 'redacts the whole subtree under a secret-named key' {
            $script:Result.ParsedConfig.IdentityConfig.msi.credentials | Should -BeExactly $script:Redacted
            $script:Json | Should -Not -Match "$($script:Sentinel)-subtree"
        }

        It 'reports a parse failure without the parser message' {
            $script:Result.ParsedConfig.StateConfig | Should -BeLike 'Error parsing JSON (*)'
            $script:Json | Should -Not -Match "$($script:Sentinel)-parse"
        }

        It 'returns the redacted AgentConfig with -AsObject' {
            $asObject = Get-ArcAgentConfig -ServerName 'TEST-SRV.invalid' -AsObject
            $asObject.tenantId | Should -BeExactly 'tenant-1'
            $asObject.authentication.clientSecret | Should -BeExactly $script:Redacted
            $asObject.extra.apiKey | Should -BeExactly $script:Redacted
            ($asObject | ConvertTo-Json -Depth 50) | Should -Not -Match $script:Sentinel
        }
    }

    Context '-IncludeSecrets' {
        It 'returns the raw text and unredacted values (positive control for the sentinel search)' {
            $withSecrets = Get-ArcAgentConfig -ServerName 'TEST-SRV.invalid' -IncludeSecrets
            $withSecrets.ConfigFiles.AgentConfig | Should -BeExactly $script:ConfigText[$script:AgentConfigPath]
            $withSecrets.ParsedConfig.AgentConfig.authentication.clientSecret | Should -BeExactly "$($script:Sentinel)-auth"
            $withSecrets.ParsedConfig.IdentityConfig.msi.credentials.inner | Should -BeExactly "$($script:Sentinel)-subtree"
            $withSecrets.ParsedConfig.StateConfig | Should -BeLike 'Error parsing JSON: *'
            # The same -Depth 50 search reaches the deepest parsed value when it is present.
            ($withSecrets.ParsedConfig | ConvertTo-Json -Depth 50) | Should -Match "$($script:Sentinel)-subtree"
        }
    }
}

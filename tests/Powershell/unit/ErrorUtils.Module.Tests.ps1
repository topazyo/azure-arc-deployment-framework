# The error-handling utilities in module mode, where Set-StrictMode -Version Latest applies
# (AR-15, AR-58, AR-117, PR-31). Under StrictMode a dot-read of a missing property, of a
# missing hashtable key or of any property on $null throws, so:
#   - Invoke-ErrorHandler drops $null patterns and steps, reads pattern and step members
#     only when they exist, and reports ErrorHandled as a [bool] that is $true only when an
#     action's Result has a Success member that is the boolean $true;
#   - Convert-ErrorToObject turns an inner exception into an object directly (it is an
#     Exception, not an ErrorRecord) and tolerates a record without InvocationInfo;
#   - Merge-CommonHashtable is an advanced function with a mandatory -Original.
# "Fails itself" means the catch in Invoke-ErrorHandler logged with Component
# 'Invoke-ErrorHandler'; the throwing-step row is the positive control for that filter.
# Exports are called module-qualified: other suites install a global Convert-ErrorToObject
# stub when the command is absent (Monitoring.Coverage.Tests.ps1, Utils.Coverage.Tests.ps1).
BeforeAll {
    $script:ModuleName = 'AzureArcFramework'
    $script:SrcRoot = Join-Path $PSScriptRoot '..\..\..\src\Powershell'
    Import-Module (Join-Path $script:SrcRoot 'AzureArcFramework.psd1') -Force

    function script:New-ThrownRecord {
        param([string]$Message = 'boom')
        try { throw $Message } catch { $_ }
    }

    function script:New-InnerRecord {
        try {
            throw [System.InvalidOperationException]::new('outer', [System.ArgumentException]::new('inner'))
        } catch { $_ }
    }

    # A step given as a CommandInfo; the handler passes -Error <info>, which lands in $args.
    function script:Invoke-Pr31TestStep { @{ Success = $true } }

    # An advanced function cannot bind -Error (ambiguous with -ErrorAction/-ErrorVariable).
    function script:Invoke-Pr31AdvancedStep { [CmdletBinding()] param() @{ Success = $true } }
}

Describe 'Invoke-ErrorHandler in module mode' {
    BeforeEach {
        Mock Write-Log -ModuleName $script:ModuleName { }
    }

    Context 'handler configuration' {
        It 'handles the default configuration without failing itself' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31'
            ($r.ErrorHandled -is [bool]) | Should -BeTrue
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 0
            $r.ErrorInfo.Message | Should -BeExactly 'boom'
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'Error' -and $Message -eq 'Error details: boom' }
        }

        It 'handles a $null -HandlerConfig like the default configuration' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $null
            ($r.ErrorHandled -is [bool]) | Should -BeTrue
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 0
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'Error' -and $Message -eq 'Error details: boom' }
        }

        It 'reports a scriptblock step that returns Success as handled (critic repro)' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @({ @{ Success = $true } }) }
            ($r.ErrorHandled -is [bool]) | Should -BeTrue
            $r.ErrorHandled | Should -BeTrue
            @($r.Actions).Count | Should -Be 1
            $r.Actions[0].Type | Should -BeExactly 'GeneralHandler'
            $null -eq $r.Actions[0].Step | Should -BeTrue
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'does not rethrow with -ThrowException when a step handled the error' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @({ @{ Success = $true } }) } -ThrowException
            $r.ErrorHandled | Should -BeTrue
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'rethrows the original error with -ThrowException when nothing handled it' {
            $err = New-ThrownRecord
            $thrown = { AzureArcFramework\Invoke-ErrorHandler -ErrorRecord $err -Context 'pr31' -ThrowException } | Should -Throw -PassThru
            $thrown.Exception.Message | Should -BeExactly 'boom'
            $thrown.FullyQualifiedErrorId | Should -BeExactly $err.FullyQualifiedErrorId
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Level -eq 'Error' -and $Message -eq 'Error details: boom' }
        }

        It 'records the name of a step given as a command' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @((Get-Command Invoke-Pr31TestStep)) }
            $r.Actions[0].Step | Should -BeExactly 'Invoke-Pr31TestStep'
            $r.ErrorHandled | Should -BeTrue
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'fails itself on a step that is an advanced function, which cannot bind -Error' {
            # Documented limit (help of -HandlerConfig): it fails closed.
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @((Get-Command Invoke-Pr31AdvancedStep)) }
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 0
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'skips $null patterns and steps' {
            $config = @{
                Patterns     = @($null, @{ Name = 'b'; Pattern = 'boom' })
                GeneralSteps = @($null, { @{ Success = $true } })
            }
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $config
            $r.Pattern.Name | Should -BeExactly 'b'
            $r.ErrorHandled | Should -BeTrue
            @($r.Actions).Count | Should -Be 1
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }
    }

    Context 'step results' {
        It 'counts a Success of $true in a <Shape> result as handled' -TestCases @(
            @{ Shape = 'hashtable'; Step = { @{ Success = $true } } }
            @{ Shape = 'ordered dictionary'; Step = { [ordered]@{ Success = $true } } }
            @{ Shape = 'object'; Step = { [pscustomobject]@{ Success = $true } } }
            @{ Shape = 'generic dictionary'; Step = {
                    $d = [System.Collections.Generic.Dictionary[string, object]]::new()
                    $d['Success'] = $true
                    , $d
                } }
        ) {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @($Step) }
            $r.ErrorHandled | Should -BeTrue
            @($r.Actions).Count | Should -Be 1
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'treats a step result of <Shape> as unhandled without failing itself' -TestCases @(
            @{ Shape = 'Success as the string false'; Step = { @{ Success = 'false' } } }
            @{ Shape = 'Success as the number 1'; Step = { @{ Success = 1 } } }
            @{ Shape = 'Success as an array holding $true'; Step = { @{ Success = @($true) } } }
            @{ Shape = 'nothing'; Step = { $null } }
            @{ Shape = 'an empty string'; Step = { '' } }
            @{ Shape = '$false'; Step = { $false } }
            @{ Shape = '0'; Step = { 0 } }
            @{ Shape = '$true'; Step = { $true } }
            @{ Shape = 'a string'; Step = { 'ok' } }
            @{ Shape = 'an object without Success'; Step = { [pscustomobject]@{ Other = 1 } } }
            @{ Shape = 'a hashtable without Success'; Step = { @{ Other = 1 } } }
            @{ Shape = 'two outputs'; Step = { 'note'; @{ Success = $true } } }
        ) {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ GeneralSteps = @($Step) }
            ($r.ErrorHandled -is [bool]) | Should -BeTrue
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 1
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'fails itself when a step throws, even after an earlier step succeeded' {
            # Pre-existing behaviour, live since PR-31 (residual): the catch keeps ErrorHandled
            # $false. This row is also the positive control for the "fails itself" filter.
            $config = @{ GeneralSteps = @({ @{ Success = $true } }, { throw 'stepfail' }) }
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $config
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 1
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 1 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'rethrows the step''s error, not the original, when a step throws under -ThrowException' {
            # Pre-existing behaviour, live since PR-31 (residual): the catch rethrows its own error.
            $config = @{ GeneralSteps = @({ throw 'stepfail' }) }
            $thrown = { AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $config -ThrowException } | Should -Throw -PassThru
            $thrown.Exception.Message | Should -BeExactly 'stepfail'
        }
    }

    Context 'patterns' {
        It 'matches a pattern that has no ExceptionType or Handler' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ Patterns = @(@{ Name = 'b'; Pattern = 'boom' }) }
            $r.Pattern.Name | Should -BeExactly 'b'
            @($r.Actions).Count | Should -Be 0
            $r.ErrorHandled | Should -BeFalse
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'matches an object pattern that has no ExceptionType or Handler' {
            $pattern = [pscustomobject]@{ Name = 'o'; Pattern = 'boom' }
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ Patterns = @($pattern) }
            $r.Pattern.Name | Should -BeExactly 'o'
            @($r.Actions).Count | Should -Be 0
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'records no pattern when none matches' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig @{ Patterns = @(@{ Name = 'x'; Pattern = 'zzz' }) }
            $r.PSObject.Properties.Name | Should -Not -Contain 'Pattern'
            $r.ErrorHandled | Should -BeFalse
            @($r.Actions).Count | Should -Be 0
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'matches a pattern by ExceptionType alone' {
            $record = [System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new('typed'), 'Pr31.Id,InvalidOperationException', 'InvalidOperation', $null)
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord $record -Context 'pr31' -HandlerConfig @{ Patterns = @(@{ Name = 't'; ExceptionType = 'InvalidOperation' }) }
            $r.Pattern.Name | Should -BeExactly 't'
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'runs a matching pattern handler and records the pattern name' {
            $config = @{ Patterns = @(@{ Name = 'b'; Pattern = 'boom'; Handler = { @{ Success = $true } } }) }
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $config
            $r.ErrorHandled | Should -BeTrue
            @($r.Actions).Count | Should -Be 1
            $r.Actions[0].Type | Should -BeExactly 'PatternHandler'
            $r.Actions[0].Pattern | Should -BeExactly 'b'
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }

        It 'Find-ErrorPattern skips a $null pattern it is given directly' {
            $found = InModuleScope $script:ModuleName {
                Find-ErrorPattern -ErrorObj ([pscustomobject]@{ Message = 'boom'; ErrorId = 'boom' }) -Patterns @($null, @{ Name = 'b'; Pattern = 'boom' })
            }
            $found.Name | Should -BeExactly 'b'
        }

        It 'runs a matching pattern handler that has no Name' {
            $config = @{ Patterns = @(@{ Pattern = 'boom'; Handler = { @{ Success = $true } } }) }
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-ThrownRecord) -Context 'pr31' -HandlerConfig $config
            $r.ErrorHandled | Should -BeTrue
            @($r.Actions).Count | Should -Be 1
            $null -eq $r.Actions[0].Pattern | Should -BeTrue
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }
    }

    Context 'inner exceptions' {
        It 'converts an error with an inner exception without failing itself' {
            $r = AzureArcFramework\Invoke-ErrorHandler -ErrorRecord (New-InnerRecord) -Context 'pr31'
            $r.ErrorInfo.Message | Should -BeExactly 'outer'
            $r.ErrorInfo.InnerException.Message | Should -BeExactly 'inner'
            Should -Invoke Write-Log -ModuleName $script:ModuleName -Times 0 -Exactly -ParameterFilter { $Component -eq 'Invoke-ErrorHandler' }
        }
    }
}

Describe 'Convert-ErrorToObject in module mode' {
    It 'converts the inner exception directly with -IncludeInnerException' {
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord (New-InnerRecord) -IncludeInnerException
        $o.Message | Should -BeExactly 'outer'
        $o.InnerException.Type | Should -BeExactly 'System.ArgumentException'
        $o.InnerException.Message | Should -BeExactly 'inner'
    }

    It 'converts each record from the pipeline with its own inner exception' {
        $first = try { throw [System.InvalidOperationException]::new('o1', [System.ArgumentException]::new('i1')) } catch { $_ }
        $second = try { throw [System.InvalidOperationException]::new('o2', [System.ArgumentException]::new('i2')) } catch { $_ }
        $objects = @($first, $second | AzureArcFramework\Convert-ErrorToObject -IncludeInnerException)
        $objects.Count | Should -Be 2
        $objects[0].InnerException.Message | Should -BeExactly 'i1'
        $objects[1].InnerException.Message | Should -BeExactly 'i2'
    }

    It 'follows a chain of inner exceptions' {
        $deep = [System.IO.IOException]::new('deep')
        $record = try {
            throw [System.InvalidOperationException]::new('outer', [System.ArgumentException]::new('inner', $deep))
        } catch { $_ }
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord $record -IncludeInnerException
        $o.InnerException.InnerException.Type | Should -BeExactly 'System.IO.IOException'
        $o.InnerException.InnerException.Message | Should -BeExactly 'deep'
    }

    It 'carries -IncludeStackTrace into the inner exception only when it is given' {
        $with = AzureArcFramework\Convert-ErrorToObject -ErrorRecord (New-InnerRecord) -IncludeInnerException -IncludeStackTrace
        $without = AzureArcFramework\Convert-ErrorToObject -ErrorRecord (New-InnerRecord) -IncludeInnerException
        $with.InnerException | Should -BeOfType [pscustomobject]
        $with.InnerException.PSObject.Properties.Name | Should -Contain 'StackTrace'
        $without.InnerException.PSObject.Properties.Name | Should -Not -Contain 'StackTrace'
    }

    It 'leaves out the inner exception without -IncludeInnerException' {
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord (New-InnerRecord)
        $o.PSObject.Properties.Name | Should -Not -Contain 'InnerException'
        $o.Message | Should -BeExactly 'outer'
    }

    It 'adds no inner exception for an error that has none, with -IncludeInnerException' {
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord (New-ThrownRecord) -IncludeInnerException
        $o.PSObject.Properties.Name | Should -Not -Contain 'InnerException'
        $o.Message | Should -BeExactly 'boom'
    }

    It 'converts a record that has no InvocationInfo' {
        $record = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('x'), 'Pr31.Null', 'NotSpecified', $null)
        $null -eq $record.InvocationInfo | Should -BeTrue
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord $record
        $o.Message | Should -BeExactly 'x'
        $o.ErrorId | Should -BeExactly 'Pr31.Null'
        $null -eq $o.InvocationInfo | Should -BeTrue
    }

    It 'keeps the invocation details of a thrown record' {
        $record = try { throw 'pr31-line' } catch { $_ }
        $o = AzureArcFramework\Convert-ErrorToObject -ErrorRecord $record
        $o.InvocationInfo.ScriptLineNumber | Should -BeGreaterThan 0
        $o.InvocationInfo.Line | Should -Match "throw 'pr31-line'"
    }
}

Describe 'Merge-CommonHashtable in module mode' {
    It 'declares [CmdletBinding()]' {
        $path = Join-Path $script:SrcRoot 'utils\Merge-CommonHashtable.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Merge-CommonHashtable' }, $true)
        @($fn.Body.ParamBlock.Attributes.TypeName.Name) | Should -Contain 'CmdletBinding'
    }

    It 'refuses a $null -Original at binding' {
        $thrown = { AzureArcFramework\Merge-CommonHashtable -Original $null -Update @{} } | Should -Throw -PassThru
        $thrown.FullyQualifiedErrorId | Should -BeLike 'ParameterArgumentValidationErrorNullNotAllowed*'
    }

    It 'returns a copy of -Original when -Update is $null or omitted' {
        $original = @{ a = 1 }
        $fromNull = AzureArcFramework\Merge-CommonHashtable -Original $original -Update $null
        $omitted = AzureArcFramework\Merge-CommonHashtable -Original $original
        $fromNull.a | Should -Be 1
        $omitted.a | Should -Be 1
        [object]::ReferenceEquals($fromNull, $original) | Should -BeFalse
        [object]::ReferenceEquals($omitted, $original) | Should -BeFalse
    }

    It 'still binds -Original and -Update by position' {
        $r = AzureArcFramework\Merge-CommonHashtable @{ a = 1 } @{ b = 2 }
        $r.a | Should -Be 1
        $r.b | Should -Be 2
    }

    It 'still accepts an empty -Original' {
        $r = AzureArcFramework\Merge-CommonHashtable -Original @{} -Update @{ x = 42 }
        $r.x | Should -Be 42
        $r.Count | Should -Be 1
    }
}

Describe 'Error utility files load in the legacy core module' {
    # core/ArcDeploymentFramework.psm1:68-77 dot-sources a utils file only when every top-level
    # statement is a function definition and the file has no param block; otherwise it skips
    # the file silently.
    It 'has only function definitions at the top level of <File>' -TestCases @(
        @{ File = 'Invoke-ErrorHandler.ps1' }
        @{ File = 'Convert-ErrorToObject.ps1' }
        @{ File = 'Merge-CommonHashtable.ps1' }
    ) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:SrcRoot "utils\$File"), [ref]$null, [ref]$null)
        $other = @($ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $other.Count | Should -Be 0
        @($ast.EndBlock.Statements).Count | Should -BeGreaterThan 0
        $null -eq $ast.ParamBlock | Should -BeTrue
    }
}

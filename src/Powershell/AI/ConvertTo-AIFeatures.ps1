<#
.SYNOPSIS
Converts raw diagnostics or telemetry records into AI feature objects.

.DESCRIPTION
Accepts input records plus either an inline feature definition or a path to a JSON
feature-definition file, then emits feature objects suitable for downstream model
inference and recommendation workflows.

.PARAMETER InputData
Raw diagnostics, event, or telemetry records to transform.

.PARAMETER FeatureDefinition
Optional feature-definition object or path to a JSON file.

.PARAMETER LogPath
Activity log path for feature-engineering steps.

.OUTPUTS
PSCustomObject[]

.EXAMPLE
ConvertTo-AIFeatures -InputData $events -FeatureDefinition '.\feature-definition.json'

.NOTES
When no valid feature definition is provided, the function falls back to default
keyword and numeric-property extraction rules.
#>

Function ConvertTo-AIFeatures {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory=$true)]
        [object[]]$InputData,

        [Parameter(Mandatory=$false)]
        [object]$FeatureDefinition, # Can be a hashtable or path to JSON file

        [Parameter(Mandatory=$false)]
        [string]$LogPath = "C:\ProgramData\AzureArcFramework\Logs\ConvertToAIFeatures_Activity.log"
    )

    # --- Logging Function (for script activity) ---
    function Write-ActivityLog {
        param (
            [string]$Message,
            [string]$Level = "INFO", # INFO, WARNING, ERROR
            [string]$Path = $LogPath
        )
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $logEntry = "[$timestamp] [$Level] $Message"

        try {
            if (-not (Test-Path (Split-Path $Path -Parent) -PathType Container)) {
                New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -Path $Path -Value $logEntry -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            Write-Warning "ACTIVITY_LOG_FAIL: Failed to write to activity log file $Path. Error: $($_.Exception.Message). Logging to console instead."
            Write-Verbose $logEntry
        }
    }

    Write-ActivityLog "Starting ConvertTo-AIFeatures script. InputData count: $($InputData.Count)."

    $loadedFeatureDef = $null
    if ($FeatureDefinition) {
        if ($FeatureDefinition -is [string]) { # Assume it's a path
            $featureDefPath = $FeatureDefinition
            Write-ActivityLog "Loading FeatureDefinition from path: $featureDefPath"
            if (Test-Path $featureDefPath -PathType Leaf) {
                try {
                    # ForEach-Object unwraps a definition in [ ] on 5.1, as PowerShell 7 does itself.
                    $loadedFeatureDef = Get-Content -Path $featureDefPath -Encoding UTF8 -Raw | ConvertFrom-Json -ErrorAction Stop | ForEach-Object { $_ }
                    Write-ActivityLog "Successfully loaded FeatureDefinition from JSON."
                } catch {
                    Write-ActivityLog "Failed to load or parse FeatureDefinition JSON from '$featureDefPath'. Error: $($_.Exception.Message)" -Level "ERROR"
                }
            } else {
                Write-ActivityLog "FeatureDefinition path not found: $featureDefPath" -Level "ERROR"
            }
        } elseif ($FeatureDefinition -is [hashtable] -or $FeatureDefinition -is [pscustomobject]) {
            Write-ActivityLog "Using provided FeatureDefinition object."
            $loadedFeatureDef = $FeatureDefinition
        } else {
            Write-ActivityLog "Invalid FeatureDefinition parameter type: $($FeatureDefinition.GetType().FullName). Expected path (string) or object (hashtable/pscustomobject)." -Level "ERROR"
        }
    }

    # A definition may omit any field except propertyName. Under the module's StrictMode a dot-read of a missing field throws.
    $readField = { param($o, $n) if ($o -is [System.Collections.IDictionary]) { $o[$n] } elseif ($o.PSObject.Properties[$n]) { $o.PSObject.Properties[$n].Value } }
    if ($loadedFeatureDef) {
        $sections = 'textProperties', 'numericalProperties', 'dateTimeProperties' | Where-Object {
            if ($loadedFeatureDef -is [System.Collections.IDictionary]) { $loadedFeatureDef.Contains($_) } else { $loadedFeatureDef.PSObject.Properties[$_] }
        }
        if (-not $sections) {
            throw 'The FeatureDefinition has none of textProperties, numericalProperties and dateTimeProperties.'
        }
    }

    $engineeredData = [System.Collections.ArrayList]::new()

    if (-not $loadedFeatureDef) {
        Write-ActivityLog "No valid FeatureDefinition provided or loaded. Using default hardcoded feature engineering."
        $defaultKeywords = @("error", "fail", "success", "warning", "timeout", "unavailable", "exception", "critical", "fatal")

        foreach ($item in $InputData) {
            $features = [ordered]@{}
            # $features.Add("InputObject_Original", $item) # Optional: include original for reference, can make output large

            # Default: Keyword counts from 'Message' property
            if ($item.PSObject.Properties['Message'] -and $item.Message -is [string]) {
                foreach ($keyword in $defaultKeywords) {
                    $count = ([regex]::Matches($item.Message, [regex]::Escape($keyword), "IgnoreCase")).Count
                    $features.Add("Feature_Message_Keyword_$(($keyword -replace '\s','_'))_Count", $count)
                }
            }

            # Default: Include EventId if it exists and is numeric
            if ($item.PSObject.Properties['EventId'] -and $item.EventId -match "^\d+$") { # Check if it's a string of digits or a number
                $features.Add("Feature_EventId", [int]$item.EventId)
            }

            # Default: Include Value if it exists and is numeric (example for performance counters).
            # Windows PowerShell 5.1 reads a JSON fraction as [decimal], PowerShell 7 as [double].
            if ($item.PSObject.Properties['Value'] -and ($item.Value -is [double] -or $item.Value -is [int] -or $item.Value -is [long] -or $item.Value -is [decimal])) {
                 $features.Add("Feature_Value", $item.Value)
            } elseif ($item.PSObject.Properties['Count'] -and ($item.Count -is [double] -or $item.Count -is [int] -or $item.Count -is [long] -or $item.Count -is [decimal])) { # Common for grouped events
                  $features.Add("Feature_Count", $item.Count)
            }


            $engineeredData.Add([PSCustomObject]$features) | Out-Null
        }
    } else {
        Write-ActivityLog "Using FeatureDefinition to engineer features."
        foreach ($item in $InputData) {
            $features = [ordered]@{}
            # $features.Add("InputObject_Original", $item)

            # Process Text Properties
            $definitions = & $readField $loadedFeatureDef 'textProperties'
            if ($definitions) {
                foreach ($textPropDef in $definitions) {
                    $propName = $textPropDef.propertyName
                    $vectorization = & $readField $textPropDef 'vectorization'
                    $keywords = & $readField $textPropDef 'keywords'
                    if ($item.PSObject.Properties[$propName] -and $item.$propName -is [string]) {
                        $propValue = $item.$propName
                        if ($vectorization -eq "KeywordCount" -and $keywords) {
                            foreach ($keyword in $keywords) {
                                $count = ([regex]::Matches($propValue, [regex]::Escape($keyword), "IgnoreCase")).Count
                                $features.Add("Feature_$(($propName -replace '\s','_'))_Keyword_$(($keyword -replace '\s','_'))_Count", $count)
                            }
                        } elseif ($vectorization -eq "CategoricalMapping") {
                             Write-ActivityLog "FeatureDefinition: 'CategoricalMapping' for text is noted but not fully implemented in this version. Requires predefined categories." -Level "WARNING"
                             # Placeholder: $features.Add("Feature_$(($propName -replace '\s','_'))_Category", $propValue) # Or map to int if categories provided
                        } else {
                            Write-ActivityLog "FeatureDefinition: Unsupported text vectorization '$vectorization' for property '$propName'." -Level "WARNING"
                        }
                    } else { Write-ActivityLog "FeatureDefinition: Text property '$propName' not found or not a string in input item." -Level "DEBUG" }
                }
            }

            # Process Numerical Properties
            $definitions = & $readField $loadedFeatureDef 'numericalProperties'
            if ($definitions) {
                foreach ($numPropDef in $definitions) {
                    $propName = $numPropDef.propertyName
                    $normalization = & $readField $numPropDef 'normalization'
                    if ($item.PSObject.Properties[$propName] -and ($item.$propName -is [double] -or $item.$propName -is [int] -or $item.$propName -is [long] -or $item.$propName -is [decimal])) {
                        if ($normalization -eq "None" -or -not $normalization) {
                            $features.Add("Feature_$(($propName -replace '\s','_'))", $item.$propName)
                        } else {
                            Write-ActivityLog "FeatureDefinition: Normalization type '$normalization' for numerical property '$propName' is noted but not implemented. Using raw value." -Level "WARNING"
                            $features.Add("Feature_$(($propName -replace '\s','_'))", $item.$propName) # Default to raw value
                        }
                    } else { Write-ActivityLog "FeatureDefinition: Numerical property '$propName' not found or not a number in input item." -Level "DEBUG" }
                }
            }

            # Process DateTime Properties
            $definitions = & $readField $loadedFeatureDef 'dateTimeProperties'
            if ($definitions) {
                foreach ($dtPropDef in $definitions) {
                    $propName = $dtPropDef.propertyName
                    $extract = & $readField $dtPropDef 'extract'
                    $dtValue = $null
                    if ($item.PSObject.Properties[$propName]) { $dtValue = $item.$propName }
                    # Windows PowerShell 5.1 leaves a JSON date as text. Only text that starts with yyyy-MM-dd is parsed:
                    # TryParse alone also takes '10:30' and '1.5' and fills in the rest from today's date.
                    if ($dtValue -is [string] -and $dtValue -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}') {
                        $dtParsed = [datetime]::MinValue
                        if ([datetime]::TryParse($dtValue, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$dtParsed)) { $dtValue = $dtParsed }
                    }
                    if ($dtValue -is [datetime]) {
                        if ($extract -contains "DayOfWeek") {
                            $features.Add("Feature_$(($propName -replace '\s','_'))_DayOfWeek", [int]$dtValue.DayOfWeek)
                        }
                        if ($extract -contains "HourOfDay") {
                            $features.Add("Feature_$(($propName -replace '\s','_'))_HourOfDay", $dtValue.Hour)
                        }
                        # Add more extractions like Month, Year, Minute etc. if needed
                    } else { Write-ActivityLog "FeatureDefinition: DateTime property '$propName' not found or not a date in input item." -Level "DEBUG" }
                }
            }
            $engineeredData.Add([PSCustomObject]$features) | Out-Null
        }
    }

    Write-ActivityLog "ConvertTo-AIFeatures script finished. Processed $($InputData.Count) items, generated $($engineeredData.Count) feature sets."
    return $engineeredData
}

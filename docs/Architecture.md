# Azure Arc Framework Architecture

## Overview

The Azure Arc Framework helps to deploy and troubleshoot the Azure Arc agent. A PowerShell module checks prerequisites, builds the onboarding command and runs diagnostics. A Python engine scores deployment risk from models that you train. The [README](../README.md) lists what is not implemented.

## System Architecture

```mermaid
graph TD
    A[PowerShell Core] -->|Manages| B[Deployment Engine]
    A -->|Controls| C[Monitoring Engine]
    A -->|Orchestrates| D[AI Engine]
    
    B -->|Builds onboarding command for| E[Arc Agent]
    
    C -->|Monitors| E
    C -->|Collects| F[AMA Agent]
    
    D -->|Analyzes| G[Telemetry]
    D -->|Predicts| H[Issues]
    D -->|Recommends| I[Actions]
    
    G -->|Passed by the caller| D
```

## Component Architecture

### 1. PowerShell Core Components

#### Deployment Engine
- Prerequisites validation
- Onboarding command generation: `New-ArcDeployment` returns the `azcmagent connect` command and never runs it
- Agent installation and rollback are not implemented: the backup, install and restore helpers that `Deploy-ArcAgent` calls throw 'not implemented'
- Azure Monitor Agent (AMA) installation does not work: `Install-AMAExtension` first calls `Test-AMAPrerequisites`, which does not exist
- Configuration management
- Error handling
- Validation and verification

#### Monitoring Engine
- `Start-ArcDiagnostics` collects diagnostics for one server. Its system state is incomplete, because some of the commands that it calls do not exist. Log collection is not implemented.
- `Test-DeploymentHealth` cannot pass yet, because the agent status check that it calls is not implemented
- The module loads only `Install-AMAExtension.ps1` and `Set-DataCollectionRules.ps1` from `src/Powershell/monitoring`. It does not load the other files there. Some are scripts, and some only define functions.

#### Management Engine
- Configuration updates
- Resource management
- Security compliance checks do not work: the scripts in `src/Powershell/security` call functions that do not exist, and the module does not load them

### 2. Python AI Components

#### PredictiveAnalyticsEngine
- Runs model inference with ArcPredictor and pattern analysis with PatternAnalyzer on one telemetry record
- Returns a risk score, predictions, patterns and recommendations
- Does not call TelemetryProcessor or RootCauseAnalyzer, which are library classes

#### TelemetryProcessor
- Preprocesses server telemetry data
- Has an anomaly detection step that never reports an anomaly, because `process_telemetry` gives it one sample per call. The engine's anomaly result comes from ArcPredictor.
- Is a library class: the engine does not call it

#### PatternAnalyzer
- Recognizes temporal, behavioral, and failure patterns
- Analyzes performance trends
- Needs several records for temporal and behavioral patterns, trends and failure precursors. The engine passes one record, so with the default settings it finds none of those.

#### ArcPredictor
- Executes model inference for failure prediction
- Loads trained models and scalers from the directory given with `--modeldir` (`-AIModelDirectory` in PowerShell), not from the configuration file. The default is `models_placeholder` beside the engine script.
- Returns probabilities for health and failure, and a score for anomalies

#### RootCauseAnalyzer
- Performs automated root cause analysis on detected issues
- Correlates patterns and anomalies
- Provides actionable recommendations
- Is a library class: the engine does not call it

#### ArcRemediationLearner
- Counts the outcomes of each remediation action per error type, in memory, for one engine run
- Does not save the counts, so nothing is learned across runs
- Runs only when `--remediationoutcomejson` is given. `--exportretrainpath` then writes the retrain requests to a file, but with the default batch size of 10 one run queues none, so the list is empty.

### 3. Integration Layer

```mermaid
graph LR
    A[PowerShell Components] -->|Data| B[Integration Layer]
    C[Python Components] -->|Analysis| B
    B -->|Actions| A
```

## Security Architecture

### Authentication Flow
```mermaid
sequenceDiagram
    participant Server
    participant Arc
    participant Azure
    Server->>Arc: Initialize Connection
    Arc->>Azure: Authenticate
    Azure->>Arc: Token
    Arc->>Server: Configure
    Server->>Azure: Connect
```

The Azure Connected Machine agent performs this flow when the operator runs the onboarding command. The framework does not.

### Security Components
- Certificate management
- TLS configuration
- Network security
- Identity management
- Access check on the model directory before the engine loads models

## Data Flow

### Telemetry Collection
```mermaid
graph LR
    A[Server] -->|Metrics| B[Arc Agent]
    A -->|Logs| C[AMA Agent]
    B -->|Status| D[Azure Control Plane]
    C -->|Data| E[Log Analytics]
```

The AI engine does not read Log Analytics. It analyzes the record that the caller passes with `-ServerData` (`--serverdatajson`). Any model feature that the record lacks counts as 0.0, and without a record that is every feature.

### AI Processing
```mermaid
graph TD
    A[Telemetry record] -->|Feature preparation| B[ArcPredictor]
    A -->|One record| C[PatternAnalyzer]
    B -->|Predictions| D[Risk score and recommendations]
    C -->|Patterns| D
    T[ArcModelTrainer, run separately] -->|Trained models| B
```

The engine returns its recommendations and does not act on them. It does not train models.

## Error Handling

### Error Flow
```mermaid
graph TD
    A[Error Detection] -->|Analyze| B[Error Classification]
    B -->|Evaluate| C{Remediation Available?}
    C -->|Yes| D[Limited Remediation]
    C -->|No| E[Manual Intervention]
    D -->|Verify| F[Validation]
    E -->|Document| G[Logging]
```

These exported commands run remediation steps:
- `Start-ArcRemediation` restarts the Arc or AMA agent service. It asks first unless `-AutoApprove` or `-Confirm:$false` is given.
- `Start-ArcTroubleshooter` and `Start-AIEnhancedTroubleshooting` call `Start-ArcRemediation` when `-AutoRemediate` is given. It does not handle the findings that they pass, so these are reported as `NotImplemented` and nothing is restarted.
- The remediation actions of `Start-AIRemediationWorkflow`, with its default stage files, run only programs in `src/Powershell/remediation/actions/allowlist.json`, which today holds only Disk Cleanup. The workflow asks first in the default `Assisted` mode, but not in `Automatic` mode. The actions run on the local computer, whatever `-ServerName` says.

## Scalability Architecture

Not implemented. The commands work on one server per call. An internal helper, `Invoke-ParallelOperation`, exists, but no command calls it.

## Integration Points

### Azure Services
- Azure Arc
- Azure Monitor
- Azure Policy: one internal helper queries the compliance state, but no exported command calls it

### External Systems
None. The code has no SIEM, CMDB or ticketing integration.

## Configuration Management

- The Python engine reads `ai_config.json`. `Start-ArcTroubleshooter` reads `analysis-patterns.json`, but its checks are hard-coded and ignore the patterns.
- The module also loads `server_inventory.json` and `validation_matrix.json`, but no command uses the loaded values.
- The internal function `Set-DataCollectionRules` reads `dcr-templates.json`, but refuses the shipped templates because they name no location or resource group.
- No code reads `deployment-templates.json`, `monitoring-profiles.json` or `remediation-templates.json`. Only scripts that the module does not load read `security-baseline.json`.
- `Start-ArcTroubleshooter` runs the internal function `Test-ConfigurationDrift`, which compares the local machine with a baseline file (`-DriftBaselinePath`). Built-in checks replace each section that the file does not provide, or all of them when the file is missing or unreadable. The command reports the differences and changes nothing.

## Monitoring Architecture

The checks run once, when a command or script is started. Nothing monitors a server continuously.

## Maintenance and Updates

Not implemented. No command updates the agent.

# CLI Reference - Azure Arc Predictive Toolkit

This document provides formal documentation for all command-line interfaces in the Azure Arc Predictive Toolkit.

## Overview

The toolkit provides two primary Python CLI entry points:

| CLI | Purpose | Primary Caller |
|-----|---------|----------------|
| `invoke_ai_engine.py` | Full predictive analytics (risk scoring, patterns, predictions) | `Get-PredictiveInsights.ps1` |
| `run_predictor.py` | Direct model prediction (inference only) | Direct use or PowerShell scripts |

---

## invoke_ai_engine.py

**Location:** `src/Python/invoke_ai_engine.py`

**Purpose:** Main AI engine interface providing comprehensive predictive analytics including risk scoring, pattern analysis, anomaly detection, and failure prediction.

### Synopsis

```bash
python invoke_ai_engine.py --servername <name> --modeldir <dir> [options]
```

### Required Parameters

| Parameter | Type | Description |
|-----------|------|-------------|
| `--servername` | string | **REQUIRED.** Name/ID of the server to analyze. Used for identification in results and logging. |

### Optional Parameters

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `--analysistype` | choice | `Full` | Type of analysis: `Full`, `Health`, `Failure`, `Anomaly` |
| `--serverdatajson` | JSON string | None | Server telemetry data as JSON string |
| `--remediationoutcomejson` | JSON string | None | Feedback from remediation actions for learning |
| `--configpath` | path | `src/config/ai_config.json` | Path to AI configuration file |
| `--modeldir` | path | `src/Python/models_placeholder` | Directory that holds the trained model files. Needed in practice: the default folder is not in the repository, so without this option the engine exits with code 2 unless you created and filled that folder |
| `--exportretrainpath` | path | None | Path to write pending retrain requests as JSON; consumed when `--consumeexportqueue` is set. No file is written without `--remediationoutcomejson`. One run records at most one outcome, so with the default `remediation_update_batch_size` of 10 it adds no retrain request and the exported list is empty |
| `--consumeexportqueue` | flag | false | Clear/consume the retrain request queue after exporting instead of peeking |
| `--correlation-id` | string | None | Opaque trace ID injected by the PowerShell caller (`$CorrelationId`); when non-empty, echoed in the JSON result on stdout and as the top-level `correlation_id` of each JSON error on stderr, for cross-process tracing |

### Analysis Types

- **Full**: Complete analysis including health, failure prediction, and anomaly detection
- **Health**: Health assessment and risk scoring only
- **Failure**: Failure prediction and failure pattern analysis
- **Anomaly**: Anomaly detection focused analysis

### Input JSON Schema

#### --serverdatajson

```json
{
  "server_name_id": "server-001",
  "timestamp": "2024-01-15T10:30:00.000000",
  "cpu_usage": 0.75,
  "memory_usage": 0.60,
  "disk_usage": 0.45,
  "network_latency": 50,
  "error_count": 2,
  "warning_count": 5,
  "service_restarts": 0,
  "cpu_spikes": 1,
  "memory_spikes": 0,
  "connection_drops": 0,
  "request_count": 1000,
  "response_time": 150
}
```

**Notes:**
- `server_name_id` is required. Without `--serverdatajson`, the engine uses the `--servername` value
- `timestamp` (in `--serverdatajson` and `--remediationoutcomejson`) must parse with Python's `datetime.fromisoformat` after a trailing `Z` becomes `+00:00` and a fraction is cut to six digits. PowerShell's `ToString('o')` output, with or without an offset, is accepted, as are naive values and a date alone; a value that does not parse (for example a culture-formatted `12/8/2026 10:15:30 AM`) exits 2
- Metric values should be normalized (0.0-1.0) for percentages
- Extra fields are tolerated for forward compatibility
- Missing numeric fields default to 0.0

#### --remediationoutcomejson

`error_type`, `action` and `success` (a boolean) are required; other fields are allowed, `context` must be an object, and `timestamp` follows the note above. `Start-AIRemediationWorkflow`, with `-EnableRemediationTelemetry` set, sends these top-level fields, with more keys in `context`:

```json
{
  "error_type": "ServiceRestartLoop",
  "action": "REM_RestartService_Generic",
  "success": true,
  "outcome": "Success",
  "server_name": "SERVER01",
  "timestamp": "2026-12-08T10:15:30.0000000+00:00",
  "context": {
    "severity": "High",
    "implementation_type": "Manual"
  }
}
```

### Output JSON Schema

#### Success Response (stdout)

```json
{
  "overall_risk": {
    "score": 0.41,
    "level": "Medium",
    "confidence": 0.47,
    "contributing_factors": [
      {"factor": "Anomalous Behavior", "impact": 0.61, "category": "Anomaly"}
    ],
    "analysis_scope": ["health_prediction", "failure_prediction", "anomaly_detection"]
  },
  "health_status": {
    "prediction": {"healthy_probability": 0.6, "unhealthy_probability": 0.4},
    "feature_impacts": {"cpu_usage": 0.18, "memory_usage": 0.07, "error_count": -0.43},
    "timestamp": "2026-12-18T10:55:59.863409"
  },
  "failure_risk": {
    "prediction": {"failure_probability": 0.13, "normal_probability": 0.87},
    "feature_impacts": {"service_restarts": -0.3, "error_count": -0.51},
    "risk_level": "Low",
    "timestamp": "2026-12-18T10:55:59.870471"
  },
  "anomalies": {
    "is_anomaly": true,
    "anomaly_score": -0.61,
    "timestamp": "2026-12-18T10:55:59.881595"
  },
  "patterns": {
    "temporal": {"daily": {}, "weekly": {}, "monthly": {}, "recommendations": []},
    "behavioral": {"clusters": {}, "recommendations": []},
    "failure": {"common_causes": [], "precursors": [], "impact_analysis": {}, "recommendations": []},
    "performance": {"bottlenecks": {}, "resource_usage": {}, "trends": {}, "recommendations": []}
  },
  "recommendations": [
    {
      "category": "Anomaly",
      "action": "Investigate Anomalous Behavior",
      "priority": 0.61,
      "details": "Investigate and address detected anomalous behavior"
    }
  ],
  "input_servername": "server-001",
  "input_analysistype": "Full"
}
```

Under `--analysistype` Health, Failure or Anomaly, the keys of the predictors that did not run (`health_status`, `failure_risk`, `anomalies`) are `null`, and `overall_risk.confidence` is `null` under Anomaly. The example is shortened: it lists some of the feature impacts and one recommendation, and trims the contents of the four pattern families.

#### Error Response (stderr)

```bash
python invoke_ai_engine.py --servername "server-001" --configpath "missing.json" --correlation-id "c0ffee00-1234"
```

```json
{
  "error": "FileNotFoundError",
  "message": "Configuration file not found at: /path/to/missing.json",
  "timestamp": "2024-01-15T10:30:15.123456+00:00",
  "correlation_id": "c0ffee00-1234",
  "details": {
    "config_path": "/path/to/missing.json"
  },
  "input_servername": "server-001",
  "input_analysistype": "Full"
}
```

In `message`, `details`, `input_servername` and `input_analysistype`, text that looks like a secret is replaced with `*** REDACTED ***`: `AccountKey=`, `AccessKey=` or `SharedAccessSignature=` with everything after it up to the next semicolon, a label such as `password`, `secret`, `token`, `api_key`, `account_key` or `sig` with the word or quoted value after its `=` or `:` (even when that word is not a secret), a bearer token whose parts are joined by periods, a Microsoft Entra client secret, and a run of 40 or more base64 characters that ends in `=`. In `details`, the whole value under such a name is replaced. The text of an argument parsing error is redacted in the same way. Do not rely on this to pass secrets in arguments or configuration values.

### Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | General error, including a JSON payload nested deeply enough to exceed Python's recursion limit (check stderr for JSON error details) |
| 2 | Argument parsing error, an invalid --servername, --analysistype, --serverdatajson or --remediationoutcomejson (over the size, nesting or key-count limit, not valid JSON, or failing its schema, including a `timestamp` that `datetime.fromisoformat` rejects), a missing configuration file, a configuration file that is not valid JSON or cannot be decoded (including one that starts with a UTF-8 byte order mark), a configuration that fails validation, a configuration schema (`src/config/schemas/ai_config.schema.json`) that cannot be opened or parsed, a `cli_contracts.schema.json` that cannot be opened or parsed, or whose definition for a given `--serverdatajson` or `--remediationoutcomejson` is missing or empty, or a model directory that is missing, not a directory, empty, or lacks any of the nine model files (`<type>_model.pkl`, `<type>_scaler.pkl` and `<type>_feature_importance.pkl` for `health_prediction`, `anomaly_detection` and `failure_prediction`), or a predictor that returns an error instead of a prediction (for example, a saved feature list that is empty, or an object or array value in `--serverdatajson` for a feature the schema does not type) (argument parsing errors print usage; the others write JSON details to stderr) |

### Examples

```bash
# Basic usage: server name and trained models
python invoke_ai_engine.py --servername "prod-server-01" --modeldir "/var/lib/arc/models"

# Full analysis with telemetry data
python invoke_ai_engine.py \
  --servername "prod-server-01" \
  --modeldir "/var/lib/arc/models" \
  --analysistype Full \
  --serverdatajson '{"server_name_id": "prod-server-01", "cpu_usage": 0.75, "memory_usage": 0.60}'

# Custom config and model directory
python invoke_ai_engine.py \
  --servername "prod-server-01" \
  --configpath "/etc/arc/ai_config.json" \
  --modeldir "/var/lib/arc/models"
```

---

## run_predictor.py

**Location:** `src/Python/run_predictor.py`

**Purpose:** Direct interface to ArcPredictor for model inference. Use this for lightweight predictions without the full analytics pipeline.

### Synopsis

```bash
python run_predictor.py --server-name <name> --telemetrydatajson <json> --model-dir <dir> [options]
```

### Required Parameters

| Parameter | Type | Description |
|-----------|------|-------------|
| `--server-name` | string | **REQUIRED.** Name/ID of the server for prediction |
| `--telemetrydatajson` | JSON string | **REQUIRED.** Telemetry data for prediction |

### Optional Parameters

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `--analysis-type` | choice | `Full` | Type: `Full`, `Health`, `Failure`, `Anomaly` |
| `--model-dir` | path | `data/models/latest` | Directory that holds the trained model files. Needed in practice: the default folder is not in the repository |
| `--config-path` | path | None | Not used. The option is kept so that existing commands still run |

When `--config-path` is given and the arguments parse, `run_predictor.py` writes this one line to stderr, before any error JSON of its own. Its stdout and exit code do not change:

```json
{"warning": "UnusedArgument", "message": "--config-path is not used: run_predictor.py reads no AI configuration file."}
```

### Input JSON Schema

#### --telemetrydatajson

```json
{
  "cpu_usage": 0.75,
  "memory_usage": 0.60,
  "disk_usage": 0.45,
  "network_latency": 50,
  "error_count": 2,
  "warning_count": 5,
  "service_restarts": 0,
  "request_count": 1000,
  "response_time": 150
}
```

**Notes:**
- The feature names come from the model files, not from `ai_config.json`
- Missing features are filled with 0.0
- Feature order is normalized using saved `feature_info` metadata

### Output JSON Schema

#### Success Response (stdout)

```json
{
  "server_name": "server-001",
  "analysis_type": "Health",
  "timestamp": "2026-12-18T08:56:03.172205+00:00",
  "health_prediction": {
    "prediction": {"healthy_probability": 0.65, "unhealthy_probability": 0.35},
    "feature_impacts": {"cpu_usage": 0.18, "memory_usage": -0.48, "error_count": -0.43},
    "timestamp": "2026-12-18T10:56:03.181108"
  }
}
```

The output holds the result of each predictor `--analysis-type` ran (`health_prediction`, `failure_prediction`, `anomaly_detection`) at the top level; the keys of the others are absent.

#### Error Response (stderr)

```bash
python run_predictor.py --server-name "server-001" --model-dir "missing" --telemetrydatajson '{"cpu_usage": 0.75}'
```

```json
{
  "error": "ModelError",
  "message": "Model directory is empty or does not exist",
  "timestamp": "2024-01-15T10:30:15.123456+00:00",
  "details": {
    "model_dir": "/path/to/missing"
  },
  "input_servername": "server-001",
  "input_analysistype": "Full"
}
```

In `message`, `details`, `input_servername` and `input_analysistype`, text that looks like a secret is replaced with `*** REDACTED ***`: `AccountKey=`, `AccessKey=` or `SharedAccessSignature=` with everything after it up to the next semicolon, a label such as `password`, `secret`, `token`, `api_key`, `account_key` or `sig` with the word or quoted value after its `=` or `:` (even when that word is not a secret), a bearer token whose parts are joined by periods, a Microsoft Entra client secret, and a run of 40 or more base64 characters that ends in `=`. In `details`, the whole value under such a name is replaced. The text of an argument parsing error is redacted in the same way. Do not rely on this to pass secrets in arguments or configuration values.

### Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success (the prediction JSON on stdout) |
| 1 | A model directory that is missing or empty, a model directory from which no model loads, or an unexpected error during the prediction run, such as a `--model-dir` that names a file or a `--telemetrydatajson` nested deeply enough to exceed Python's recursion limit (JSON details on stderr); an error before that run, such as a failed import (traceback on stderr) |
| 2 | Argument parsing error (missing or unknown option, invalid choice), an invalid `--server-name`, a `--telemetrydatajson` that is over the size or key-count limit, nested deeper than 50 levels within Python's recursion limit, not valid JSON, or fails its schema, or a `cli_contracts.schema.json` that cannot be opened or parsed, or whose `telemetryDataInput` definition is missing or empty (argument parsing errors print usage; the others write JSON details to stderr) |

### Examples

```bash
# Basic health prediction
python run_predictor.py \
  --server-name "prod-server-01" \
  --analysis-type Health \
  --model-dir "/var/lib/arc/models/production" \
  --telemetrydatajson '{"cpu_usage": 0.75, "memory_usage": 0.60}'

# Failure prediction with custom model directory
python run_predictor.py \
  --server-name "prod-server-01" \
  --analysis-type Failure \
  --model-dir "/var/lib/arc/models/production" \
  --telemetrydatajson '{"cpu_usage": 0.95, "error_count": 15}'
```

---

## PowerShell Integration

### Get-PredictiveInsights

**Location:** `src/Powershell/AI/Get-PredictiveInsights.ps1`

**Purpose:** PowerShell wrapper that calls `invoke_ai_engine.py` and returns structured results.

### Synopsis

```powershell
Get-PredictiveInsights -ServerName <string> -AIModelDirectory <string> [-AnalysisType <string>] [-ServerData <hashtable>]
```

### Parameters

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `-ServerName` | string | Yes | Target server name |
| `-AIModelDirectory` | string | No, but needed in practice | Passed to the engine as `--modeldir` (see its row above) |
| `-AnalysisType` | string | No | Full, Health, Failure, or Anomaly |
| `-ServerData` | hashtable | No | Telemetry data as PowerShell hashtable |

### Example

```powershell
# Get full predictive insights
$insights = Get-PredictiveInsights -ServerName "server-001" -AIModelDirectory "C:\ArcAI\models" -AnalysisType "Full" -ServerData @{
    cpu_usage = 0.75
    memory_usage = 0.60
    error_count = 2
}

# Access results
$insights.overall_risk.score
$insights.recommendations
```

---

## Configuration Reference

`src/config/ai_config.json` holds the feature definitions and hyperparameters of each model type. `docs/Configuration.md` lists the keys that are read, including the analysis thresholds and pattern analyzer settings that the shipped file does not set, and the shipped keys that are not read.

JSON Schema available at: `src/config/schemas/ai_config.schema.json`

---

## Contract Guarantees

These contracts are enforced by tests in `tests/Python/test_cli_contracts.py`:

1. **JSON Output**: All outputs are valid JSON
2. **Error Structure**: Errors include `error` and `message` fields
3. **Timestamp Format**: All timestamps are ISO 8601
4. **Exit Codes**: Predictable exit codes for PowerShell branching
5. **Parameter Stability**: CLI parameters are backwards-compatible
6. **Forward Compatibility**: Extra input fields are tolerated

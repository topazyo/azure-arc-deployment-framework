"""
Contract Tests for PowerShell ↔ Python Bridge

These tests validate the JSON contracts between PowerShell cmdlets (Get-PredictiveInsights)
and Python CLI scripts (invoke_ai_engine.py, run_predictor.py).

Contract tests ensure:
1. Input JSON structure matches expected schema
2. Output JSON structure matches expected schema
3. Error responses follow the defined error schema
4. Exit codes are predictable for PS error handling
"""

import pytest
import contextlib
import copy
import io
import json
import re
import subprocess
import sys
import os
import jsonschema
from datetime import datetime

# Add src to path
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src')))

import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.run_predictor as predictor_cli  # noqa: E402
from Python.common.resilience import ErrorCategory, create_error_response  # noqa: E402

# Test constants
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SRC_DIR = os.path.abspath(os.path.join(SCRIPT_DIR, '../../src'))
PYTHON_DIR = os.path.join(SRC_DIR, 'Python')
CONFIG_DIR = os.path.join(SRC_DIR, 'config')
SCHEMA_DIR = os.path.join(CONFIG_DIR, 'schemas')
AI_CONFIG_PATH = os.path.join(CONFIG_DIR, 'ai_config.json')
AI_CONFIG_SCHEMA_PATH = os.path.join(SCHEMA_DIR, 'ai_config.schema.json')
CLI_CONTRACTS_SCHEMA_PATH = os.path.join(SCHEMA_DIR, 'cli_contracts.schema.json')
CLI_REFERENCE_PATH = os.path.abspath(os.path.join(SCRIPT_DIR, '../../docs/CLI-Reference.md'))
INVOKE_AI_ENGINE = os.path.join(PYTHON_DIR, 'invoke_ai_engine.py')
RUN_PREDICTOR = os.path.join(PYTHON_DIR, 'run_predictor.py')


def assert_error_exit(result):
    """The CLIs exit 0, 1 or 2 only, and 0 means success."""
    assert result.returncode in (1, 2), f"exit code {result.returncode}"


def assert_success_exit(result):
    """A run on valid input exits 0; the end of stderr is shown when it does not."""
    assert result.returncode == 0, f"exit code {result.returncode}; stderr ends: {result.stderr[-800:]}"


def assert_error_timestamp(result):
    """Errors are JSON on stderr with an ISO 8601 timestamp."""
    datetime.fromisoformat(json.loads(result.stderr)['timestamp'])


class TestContractSchemaValidation:
    """Test that ai_config.json matches expected schema structure."""

    def test_ai_config_has_required_aicomponents_key(self):
        """Contract: ai_config.json MUST have 'aiComponents' top-level key."""
        with open(AI_CONFIG_PATH, 'r') as f:
            config = json.load(f)

        assert 'aiComponents' in config, (
            "Contract violation: ai_config.json MUST contain 'aiComponents' key. "
            "PowerShell callers depend on this structure."
        )

    def test_ai_config_model_config_structure(self):
        """Contract: aiComponents MUST contain model_config with features and models."""
        with open(AI_CONFIG_PATH, 'r') as f:
            config = json.load(f)

        ai_components = config.get('aiComponents', {})
        assert 'model_config' in ai_components, (
            "Contract violation: aiComponents MUST contain 'model_config'"
        )

        model_config = ai_components['model_config']
        assert 'features' in model_config, (
            "Contract violation: model_config MUST contain 'features'"
        )
        assert 'models' in model_config, (
            "Contract violation: model_config MUST contain 'models'"
        )

    def test_ai_config_feature_definitions_have_required_fields(self):
        """Contract: Each feature definition MUST have 'required_features' list."""
        with open(AI_CONFIG_PATH, 'r') as f:
            config = json.load(f)

        features = config['aiComponents']['model_config']['features']

        for model_type, feature_def in features.items():
            assert 'required_features' in feature_def, (
                f"Contract violation: features.{model_type} MUST have 'required_features'. "
                f"ArcPredictor depends on this for feature alignment."
            )
            assert isinstance(feature_def['required_features'], list), (
                f"Contract violation: features.{model_type}.required_features MUST be a list"
            )
            assert len(feature_def['required_features']) > 0, (
                f"Contract violation: features.{model_type}.required_features MUST not be empty"
            )


class TestInvokeAIEngineContractInputs:
    """Test invoke_ai_engine.py accepts required CLI parameters."""

    def test_servername_is_required(self):
        """Contract: --servername is REQUIRED."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--analysistype', 'Full'],
            capture_output=True,
            text=True
        )
        # Should fail without servername
        assert result.returncode != 0
        assert 'servername' in result.stderr.lower() or 'required' in result.stderr.lower()

    def test_analysistype_defaults_to_full(self):
        """Contract: --analysistype defaults to 'Full' when not provided."""
        # This test validates the contract by checking argparse behavior
        # We can't run the full script without models, but we can check the help
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--help'],
            capture_output=True,
            text=True
        )
        assert 'Full' in result.stdout  # Default value should appear in help
        assert 'Health' in result.stdout
        assert 'Failure' in result.stdout
        assert 'Anomaly' in result.stdout

    def test_modeldir_parameter_exists(self):
        """Contract: --modeldir parameter MUST exist for PS to override model location."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--help'],
            capture_output=True,
            text=True
        )
        assert '--modeldir' in result.stdout

    def test_configpath_parameter_exists(self):
        """Contract: --configpath parameter MUST exist for PS to override config."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--help'],
            capture_output=True,
            text=True
        )
        assert '--configpath' in result.stdout

    def test_serverdatajson_parameter_exists(self):
        """Contract: --serverdatajson parameter MUST exist for telemetry input."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--help'],
            capture_output=True,
            text=True
        )
        assert '--serverdatajson' in result.stdout


class TestInvokeAIEngineContractOutputs:
    """Test invoke_ai_engine.py output JSON structure."""

    @pytest.fixture
    def minimal_server_data(self):
        """Minimal valid server data JSON."""
        return json.dumps({
            "server_name_id": "test-server",
            "timestamp": datetime.now().isoformat(),
            "cpu_usage": 0.5,
            "memory_usage": 0.6
        })

    def test_invalid_json_returns_structured_error(self):
        """Contract: Invalid --serverdatajson MUST return structured error JSON to stderr."""
        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test-server',
                '--serverdatajson', 'not-valid-json{'
            ],
            capture_output=True,
            text=True
        )

        assert result.returncode != 0, "Invalid JSON should cause non-zero exit"

        # Error should be structured JSON on stderr
        try:
            error_obj = json.loads(result.stderr)
            assert 'error' in error_obj, (
                "Contract violation: Error response MUST have 'error' field"
            )
            assert 'message' in error_obj, (
                "Contract violation: Error response MUST have 'message' field"
            )
        except json.JSONDecodeError:
            pytest.fail(
                f"Contract violation: Error output MUST be valid JSON. Got: {result.stderr}"
            )

    def test_missing_config_returns_structured_error(self):
        """Contract: Missing config file MUST return structured error JSON."""
        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test-server',
                '--configpath', '/nonexistent/path/ai_config.json'
            ],
            capture_output=True,
            text=True
        )

        assert result.returncode != 0

        try:
            error_obj = json.loads(result.stderr)
            assert 'error' in error_obj
        except json.JSONDecodeError:
            pytest.fail(
                f"Contract violation: Error output MUST be valid JSON. Got: {result.stderr}"
            )

    def test_success_response_has_required_fields(self, trained_model_dir):
        """Contract: Success response MUST contain input_servername and input_analysistype (AR-77)."""
        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'contract-test-server',
                '--analysistype', 'Health',
                '--modeldir', str(trained_model_dir),
                '--configpath', AI_CONFIG_PATH
            ],
            capture_output=True,
            text=True
        )

        assert_success_exit(result)
        response = json.loads(result.stdout)
        assert 'error' not in response
        assert response.get('input_servername') == 'contract-test-server', (
            "Contract violation: Success response MUST carry input_servername"
        )
        assert response.get('input_analysistype') == 'Health', (
            "Contract violation: Success response MUST carry input_analysistype"
        )


class TestRunPredictorContractInputs:
    """Test run_predictor.py CLI parameter contracts."""

    def test_server_name_is_required(self):
        """Contract: --server-name is REQUIRED."""
        result = subprocess.run(
            [
                sys.executable, RUN_PREDICTOR,
                '--telemetrydatajson', '{"cpu_usage": 0.5}'
            ],
            capture_output=True,
            text=True
        )
        assert result.returncode != 0
        assert 'server-name' in result.stderr.lower() or 'required' in result.stderr.lower()

    def test_telemetrydatajson_is_required(self):
        """Contract: --telemetrydatajson is REQUIRED."""
        result = subprocess.run(
            [
                sys.executable, RUN_PREDICTOR,
                '--server-name', 'test-server'
            ],
            capture_output=True,
            text=True
        )
        assert result.returncode != 0

    def test_analysis_type_choices(self):
        """Contract: --analysis-type accepts only Full, Health, Failure, Anomaly."""
        result = subprocess.run(
            [sys.executable, RUN_PREDICTOR, '--help'],
            capture_output=True,
            text=True
        )
        assert 'Full' in result.stdout
        assert 'Health' in result.stdout
        assert 'Failure' in result.stdout
        assert 'Anomaly' in result.stdout


class TestRunPredictorContractOutputs:
    """Test run_predictor.py output JSON structure."""

    @staticmethod
    def run_case(case, tmp_path, model_dir):
        """run_predictor on one error input: a model dir that does not exist, or invalid JSON.

        Invalid JSON runs on a loadable model dir, so the parser is what reports it.
        """
        if case == 'missing-model-dir':
            args = ['--model-dir', str(tmp_path / 'nonexistent_models'), '--telemetrydatajson', '{"cpu_usage": 0.5}']
        else:
            args = ['--model-dir', str(model_dir), '--telemetrydatajson', 'invalid{json']
        return subprocess.run(
            [sys.executable, RUN_PREDICTOR, '--server-name', 'test', *args],
            capture_output=True,
            text=True
        )

    def test_invalid_json_returns_error_field(self, tmp_path, trained_model_dir, predictor_error_envelope):
        """Contract: Invalid JSON input MUST return an error object with category ValidationError."""
        result = self.run_case('invalid-json', tmp_path, trained_model_dir)
        response = predictor_error_envelope(result.returncode, result.stdout, result.stderr)
        assert response.get('error') == 'ValidationError', response

    def test_missing_model_dir_returns_error_json(self, tmp_path, trained_model_dir, predictor_error_envelope):
        """Contract: Missing model directory MUST return an error object with category ModelError."""
        result = self.run_case('missing-model-dir', tmp_path, trained_model_dir)
        response = predictor_error_envelope(result.returncode, result.stdout, result.stderr)
        assert response.get('error') == 'ModelError', response

    @pytest.mark.parametrize('case, code, category', [
        ('missing-model-dir', 1, 'ModelError'),
        ('invalid-json', 2, 'ValidationError'),
    ], ids=['missing-model-dir', 'invalid-json'])
    def test_error_exit_code(self, case, code, category, tmp_path, trained_model_dir, predictor_error_envelope):
        """Contract: an error run_predictor's emitter reports exits 1, or 2 for a validation error, with nothing on stdout (AR-78, AR-86).

        The category check keeps an argparse exit 2 or a crash's exit 1 from passing for the reported error.
        """
        result = self.run_case(case, tmp_path, trained_model_dir)
        assert result.returncode == code, result.stderr[-500:]
        assert result.stdout == ''
        response = predictor_error_envelope(result.returncode, result.stdout, result.stderr)
        assert response.get('error') == category, response

    def test_run_predictor_missing_model_dir_rc_nonzero_stderr(self, tmp_path, trained_model_dir):
        """Contract: a missing model directory exits 1 with one ModelError JSON object on stderr and none on stdout (AR-86).

        The model directory is checked before any model loads, so nothing else is written to stderr.
        """
        result = self.run_case('missing-model-dir', tmp_path, trained_model_dir)
        assert result.returncode == 1, result.stderr[-500:]
        assert result.stdout == ''
        response = json.loads(result.stderr)
        assert response['error'] == 'ModelError'
        assert response['input_servername'] == 'test'


class TestExitCodeContracts:
    """Test that exit codes are predictable for PowerShell error handling."""

    def test_successful_help_returns_zero(self):
        """Contract: --help MUST return exit code 0."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE, '--help'],
            capture_output=True,
            text=True
        )
        assert result.returncode == 0

    def test_missing_required_arg_returns_error_code(self):
        """Contract: Missing required arguments MUST return exit code 1 or 2."""
        result = subprocess.run(
            [sys.executable, INVOKE_AI_ENGINE],
            capture_output=True,
            text=True
        )
        assert_error_exit(result)

    def test_invalid_json_returns_error_code(self):
        """Contract: Invalid JSON input MUST return exit code 1 or 2."""
        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--serverdatajson', 'not-json'
            ],
            capture_output=True,
            text=True
        )
        assert_error_exit(result)

    @pytest.mark.parametrize('code', [0, 3, 99])
    def test_exit_check_rejects(self, code):
        """assert_error_exit fails for a success code and for codes outside the contract."""
        with pytest.raises(AssertionError):
            assert_error_exit(subprocess.CompletedProcess([], code))


class TestServerDataJsonContract:
    """Test the --serverdatajson input contract."""

    def test_minimal_server_data_accepted(self, tmp_path):
        """Contract: Minimal server data (server_name_id) SHOULD be accepted."""
        # Script will fail without models, but it should parse the JSON first
        minimal_data = json.dumps({"server_name_id": "test"})

        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--serverdatajson', minimal_data,
                '--modeldir', str(tmp_path)  # Empty dir will cause model error, not JSON error
            ],
            capture_output=True,
            text=True
        )

        # If it fails, it should NOT be due to JSON parsing
        if result.returncode != 0:
            error_output = result.stderr
            assert 'JSONDecodeError' not in error_output, (
                "Minimal valid JSON should not cause JSONDecodeError"
            )

    def test_full_server_data_accepted(self, trained_model_dir):
        """Contract: Full server telemetry data SHOULD be accepted."""
        full_data = json.dumps({
            "server_name_id": "test-server",
            "timestamp": datetime.now().isoformat(),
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
        })

        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--serverdatajson', full_data,
                '--modeldir', str(trained_model_dir)
            ],
            capture_output=True,
            text=True
        )

        assert_success_exit(result)
        response = json.loads(result.stdout)
        assert response.get('input_servername') == 'test'
        assert response.get('input_analysistype') == 'Full'  # the --analysistype default

    def test_extra_fields_are_tolerated(self, trained_model_dir):
        """Contract: Extra fields in server data SHOULD be tolerated (forward compatibility)."""
        data_with_extras = json.dumps({
            "server_name_id": "test",
            "cpu_usage": 0.5,
            "future_field_v2": "some value",
            "another_new_field": 123
        })

        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--serverdatajson', data_with_extras,
                '--modeldir', str(trained_model_dir)
            ],
            capture_output=True,
            text=True
        )

        assert_success_exit(result)
        response = json.loads(result.stdout)
        assert response.get('input_servername') == 'test'
        assert response.get('input_analysistype') == 'Full'  # the --analysistype default


class TestTimestampContract:
    """Test timestamp handling contracts."""

    def test_iso8601_timestamp_accepted(self, trained_model_dir):
        """Contract: ISO 8601 timestamps MUST be accepted."""
        data = json.dumps({
            "server_name_id": "test",
            "timestamp": "2024-01-15T10:30:00.000000"
        })

        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--serverdatajson', data,
                '--modeldir', str(trained_model_dir)
            ],
            capture_output=True,
            text=True
        )

        assert_success_exit(result)
        response = json.loads(result.stdout)
        assert response.get('input_servername') == 'test'
        assert response.get('input_analysistype') == 'Full'  # the --analysistype default

    def test_output_timestamp_is_iso8601(self, tmp_path):
        """Contract: Output timestamps MUST be ISO 8601 format."""
        # A missing config file gives a predictable error with structured output
        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'test',
                '--configpath', '/nonexistent/config.json'
            ],
            capture_output=True,
            text=True
        )
        assert_error_timestamp(result)

    @pytest.mark.parametrize('stderr', [
        pytest.param('{"timestamp": "not-a-timestamp"}', id='not-iso'),
        pytest.param('{}', id='no-timestamp'),
        pytest.param('not json', id='not-json'),
    ])
    def test_timestamp_check_rejects(self, stderr):
        """assert_error_timestamp fails for a bad or missing timestamp and for text that is not JSON."""
        with pytest.raises((ValueError, KeyError)):
            assert_error_timestamp(subprocess.CompletedProcess([], 1, stderr=stderr))


def _contract_validator(contracts, name):
    """Return a validator for one definition in cli_contracts.schema.json.

    The definitions live under the root's "$defs". The validator class comes from
    the root's "$schema" (draft-07) and checks the definition against that
    meta-schema first. A definition passed alone to jsonschema.validate carries no
    "$schema", so jsonschema checks it against the 2020-12 meta-schema, which
    rejects the definitions' "#name" "$id" values. Checking only the root would
    skip the definitions: draft-07 has no "$defs" keyword.

    The validator's schema is a root that refers to the definition, so the
    definition's "#/$defs/..." references resolve against the contracts' "$defs".
    """
    definition = contracts.get('$defs', {}).get(name)
    assert definition is not None, f"{name} definition not found under $defs in cli_contracts.schema.json"
    validator_cls = jsonschema.validators.validator_for(contracts)
    validator_cls.check_schema(definition)
    return validator_cls({"$schema": contracts["$schema"], "$defs": contracts["$defs"], "$ref": f"#/$defs/{name}"})


class TestFormalSchemaValidation:
    """Formal JSON Schema validation tests (CONT-002).

    Validates that:
    - ai_config.json conforms to ai_config.schema.json using jsonschema.validate()
    - CLI error responses conform to the errorResponse schema in cli_contracts.schema.json
    - Canonical serverDataInput payloads conform to the serverDataInput schema
    - Both schema files are syntactically valid
    - Schema rejects structurally invalid configuration
    """

    def test_schema_files_exist(self):
        """Both schema files must be present on disk."""
        assert os.path.isfile(AI_CONFIG_SCHEMA_PATH), (
            f"ai_config.schema.json not found at {AI_CONFIG_SCHEMA_PATH}"
        )
        assert os.path.isfile(CLI_CONTRACTS_SCHEMA_PATH), (
            f"cli_contracts.schema.json not found at {CLI_CONTRACTS_SCHEMA_PATH}"
        )

    def test_schema_files_are_valid_json(self):
        """Schema files must parse as valid JSON (syntactic integrity)."""
        for path in (AI_CONFIG_SCHEMA_PATH, CLI_CONTRACTS_SCHEMA_PATH):
            with open(path, 'r', encoding='utf-8') as f:
                schema = json.load(f)
            name = os.path.basename(path)
            assert schema["$schema"] == "http://json-schema.org/draft-07/schema#", f"{name} must declare draft-07"
            assert schema["$id"].endswith("/schemas/" + name), f"{name} $id must name the file"

    def test_ai_config_validates_against_schema(self):
        """Contract guarantee: ai_config.json MUST validate against ai_config.schema.json.

        This is the primary CONT-001 gate: the schema files must be enforced,
        not merely decorative.
        """
        with open(AI_CONFIG_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            schema = json.load(f)
        with open(AI_CONFIG_PATH, 'r', encoding='utf-8') as f:
            config = json.load(f)

        # Must not raise jsonschema.ValidationError
        jsonschema.validate(instance=config, schema=schema)

    def test_schema_rejects_invalid_config(self):
        """Schema must reject configs that violate required structure."""
        with open(AI_CONFIG_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            schema = json.load(f)

        # An empty dict is missing all required keys — must fail validation
        with pytest.raises(jsonschema.ValidationError):
            jsonschema.validate(instance={}, schema=schema)

    @pytest.mark.parametrize('name', [
        'errorResponse', 'serverDataInput', 'successResponse', 'predictorSuccessResponse',
        'overallRisk', 'healthPrediction', 'failurePrediction', 'anomalyDetection',
    ])
    def test_contract_definition_exists(self, name):
        """Each definition the contract tests use is present under $defs and passes the draft-07 meta-schema."""
        with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            contracts = json.load(f)

        _contract_validator(contracts, name)

    def test_error_response_validates_against_cli_contracts_schema(self):
        """CLI error output MUST conform to the errorResponse schema in cli_contracts.schema.json.

        Triggers a known-error path (missing config file) and validates the stderr
        JSON against the formal errorResponse schema.
        """
        with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            contracts = json.load(f)

        validator = _contract_validator(contracts, 'errorResponse')

        result = subprocess.run(
            [
                sys.executable, INVOKE_AI_ENGINE,
                '--servername', 'SCHEMA-TEST-SERVER',
                '--configpath', '/nonexistent/path/ai_config.json'
            ],
            capture_output=True,
            text=True
        )

        assert result.returncode != 0, "Expected non-zero exit for missing config"
        assert result.stderr.strip(), "Expected JSON error on stderr"

        try:
            error_obj = json.loads(result.stderr.strip())
        except json.JSONDecodeError as exc:
            pytest.fail(f"stderr is not valid JSON: {exc}\nstderr={result.stderr!r}")

        # Validate the actual error object against the errorResponse schema definition.
        validator.validate(error_obj)

    def test_server_data_input_example_validates_against_cli_contracts_schema(self):
        """Canonical serverDataInput payload must conform to the serverDataInput schema."""
        with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            contracts = json.load(f)

        validator = _contract_validator(contracts, 'serverDataInput')

        # Canonical minimal serverDataInput (matches CLI-Reference.md examples)
        canonical_payload = {
            "server_name_id": "TEST-SERVER-01",
            "timestamp": datetime.now().isoformat(),
            "cpu_usage": 0.85,
            "memory_usage": 0.72,
            "disk_usage": 0.60,
            "network_latency": 45,
            "error_count": 3,
            "warning_count": 12,
            "request_count": 1500,
            "response_time": 250,
        }

        # Must not raise
        validator.validate(canonical_payload)


# ----- PR-63 (AR-39, AR-90, AR-34): the output definitions describe what the CLIs print -----

ANALYSIS_TYPES = ['Full', 'Health', 'Failure', 'Anomaly']
OUTPUT_SERVER_DATA = {
    "server_name_id": "SRV63", "timestamp": "2026-12-18T09:00:00",
    "cpu_usage": 0.75, "memory_usage": 0.60, "disk_usage": 0.45, "network_latency": 50,
    "error_count": 2, "warning_count": 5, "service_restarts": 0, "cpu_spikes": 1,
    "memory_spikes": 0, "connection_drops": 0, "request_count": 1000, "response_time": 150,
}
REMEDIATION_OUTCOME = {
    "error_type": "ServiceRestartLoop", "action": "REM_RestartService_Generic", "success": True,
    "outcome": "Success", "server_name": "SERVER01", "context": {"severity": "High"},
}
ERROR_DICT = {"error": "ModelError", "message": "m"}
ENVELOPES = ['engine-config', 'predictor-modeldir', 'predictor-json', 'built-modelerror', 'built-no-details']
DROP = object()       # remove the key
FROM_FULL = object()  # copy this top-level key from the Full output of the same CLI
RESULT_KEYS = {'Health': 'health_status', 'Failure': 'failure_risk', 'Anomaly': 'anomalies'}
SUCCESS_REQUIRED = ['overall_risk', 'health_status', 'failure_risk', 'anomalies', 'patterns', 'recommendations']
RISK_REQUIRED = ['score', 'level', 'confidence', 'contributing_factors', 'analysis_scope']
RECOMMENDATION_REQUIRED = ['category', 'action', 'priority', 'details']
PATTERN_FAMILIES = ['temporal', 'behavioral', 'failure', 'performance']
LEVELS = ['Minimal', 'Low', 'Medium', 'High', 'Critical']
RISK_LEVELS = ['Low', 'Medium', 'High', 'Critical']
PREDICTION_RESULTS = {
    # id prefix: (engine key, required keys, probability keys)
    'health': ('health_status', ['prediction', 'feature_impacts', 'timestamp'],
               ['healthy_probability', 'unhealthy_probability']),
    'failure': ('failure_risk', ['prediction', 'feature_impacts', 'risk_level', 'timestamp'],
                ['failure_probability', 'normal_probability']),
}


def _variant_rows():
    """Per-type variants: a predictor that ran holds an object and a skipped one holds null."""
    rows = [pytest.param('Full', [key], None, id=f'Full-{key}-null') for key in RESULT_KEYS.values()]
    for analysis_type, own in RESULT_KEYS.items():
        rows.append(pytest.param(analysis_type, [own], None, id=f'{analysis_type}-{own}-null'))
        rows += [pytest.param(analysis_type, [key], FROM_FULL, id=f'{analysis_type}-{key}-object')
                 for key in RESULT_KEYS.values() if key != own]
    return rows


def _prediction_result_rows():
    rows = []
    for prefix, (key, required, probabilities) in PREDICTION_RESULTS.items():
        rows += [pytest.param('Full', [key, name], DROP, id=f'{prefix}-required-{name}') for name in required]
        for name in probabilities:
            path = [key, 'prediction', name]
            rows += [pytest.param('Full', path, DROP, id=f'{prefix}-required-{name}'),
                     pytest.param('Full', path, 1.01, id=f'{prefix}-{name}-above'),
                     pytest.param('Full', path, -0.01, id=f'{prefix}-{name}-below'),
                     pytest.param('Full', path, '0.5', id=f'{prefix}-type-{name}')]
        rows += [pytest.param('Full', [key, 'prediction'], 'x', id=f'{prefix}-type-prediction'),
                 pytest.param('Full', [key, 'feature_impacts'], [], id=f'{prefix}-type-feature_impacts'),
                 pytest.param('Full', [key, 'timestamp'], 5, id=f'{prefix}-type-timestamp')]
    return rows


ENGINE_REJECTED = (
    [pytest.param('Full', [key], DROP, id=f'required-{key}') for key in SUCCESS_REQUIRED]
    + [pytest.param('Full', ['risk_score'], 0.35, id='extra-risk_score'),
       pytest.param('Full', ['predictions'], {}, id='extra-predictions'),
       pytest.param('Full', ['correlation_id'], 5, id='type-correlation_id'),
       pytest.param('Full', ['remediation_outcome'], 'x', id='type-remediation_outcome'),
       pytest.param('Full', ['retrain_export'], 'x', id='type-retrain_export')]
    + [pytest.param('Full', [key], {}, id=f'shape-{key}') for key in RESULT_KEYS.values()]
    + [pytest.param('Full', ['health_status'], ERROR_DICT, id='error-dict-health_status')]
    + _variant_rows()
    + [pytest.param('Full', ['overall_risk', 'confidence'], 1.01, id='confidence-above'),
       pytest.param('Full', ['overall_risk', 'confidence'], -0.01, id='confidence-below'),
       pytest.param('Full', ['overall_risk', 'confidence'], '0.9', id='confidence-string'),
       pytest.param('Full', ['overall_risk', 'score'], 1.01, id='score-above'),
       pytest.param('Full', ['overall_risk', 'score'], -0.01, id='score-below'),
       pytest.param('Full', ['overall_risk', 'score'], '0.3', id='score-string'),
       pytest.param('Full', ['overall_risk', 'level'], 'medium', id='level-medium'),
       pytest.param('Full', ['overall_risk', 'level'], 'Severe', id='level-Severe'),
       pytest.param('Full', ['overall_risk', 'contributing_factors'], 'x', id='risk-type-contributing_factors'),
       pytest.param('Full', ['overall_risk', 'analysis_scope'], 'x', id='risk-type-analysis_scope')]
    + [pytest.param('Full', ['overall_risk', key], DROP, id=f'risk-required-{key}') for key in RISK_REQUIRED]
    + [pytest.param('Full', ['recommendations', 0, 'priority'], 'medium', id='priority-string')]
    + [pytest.param('Full', ['recommendations', 0, key], DROP, id=f'rec-required-{key}')
       for key in RECOMMENDATION_REQUIRED]
    + [pytest.param('Full', ['patterns', key], DROP, id=f'patterns-required-{key}') for key in PATTERN_FAMILIES]
    + [pytest.param('Full', ['patterns'], 'x', id='patterns-type')]
    + _prediction_result_rows()
    + [pytest.param('Full', ['failure_risk', 'risk_level'], 'Minimal', id='failure-risk_level-Minimal'),
       pytest.param('Full', ['failure_risk', 'risk_level'], 'medium', id='failure-risk_level-medium')]
    + [pytest.param('Full', ['anomalies', key], DROP, id=f'anomaly-required-{key}')
       for key in ('is_anomaly', 'anomaly_score', 'timestamp')]
    + [pytest.param('Full', ['anomalies', 'is_anomaly'], 'true', id='anomaly-type-is_anomaly'),
       pytest.param('Full', ['anomalies', 'anomaly_score'], '0.1', id='anomaly-type-anomaly_score'),
       pytest.param('Full', ['anomalies', 'timestamp'], 5, id='anomaly-type-timestamp')]
)

ENGINE_ACCEPTED = (
    [pytest.param('Full', ['overall_risk', key], edge, id=f'{key}-at-{edge}')
     for key in ('score', 'confidence') for edge in (0, 1)]
    + [pytest.param('Full', [key, 'prediction', name], edge, id=f'{prefix}-{name}-at-{edge}')
       for prefix, (key, _, probabilities) in PREDICTION_RESULTS.items()
       for name in probabilities for edge in (0, 1)]
    + [pytest.param('Full', ['overall_risk', 'level'], level, id=f'level-{level}') for level in LEVELS]
    + [pytest.param('Full', ['failure_risk', 'risk_level'], level, id=f'failure-risk_level-{level}')
       for level in RISK_LEVELS]
)

PREDICTOR_REJECTED = (
    [pytest.param('Full', [key], DROP, id=f'required-{key}') for key in ('server_name', 'analysis_type', 'timestamp')]
    + [pytest.param('Full', ['predictions'], {}, id='extra-predictions'),
       pytest.param('Full', ['error'], 'x', id='extra-error')]
    + [pytest.param('Full', [key], {}, id=f'shape-{key}')
       for key in ('health_prediction', 'failure_prediction', 'anomaly_detection')]
    + [pytest.param('Full', ['health_prediction'], ERROR_DICT, id='error-dict-health_prediction')]
)


def _run_main(monkeypatch, module, argv):
    """Run module.main() in-process with argv; return (exit code, stdout, stderr). A normal return is exit 0."""
    monkeypatch.setattr(sys, 'argv', argv)
    stdout, stderr = io.StringIO(), io.StringIO()
    code = 0
    with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
        try:
            module.main()
        except SystemExit as exc:
            code = 0 if exc.code is None else exc.code
    return code, stdout.getvalue(), stderr.getvalue()


def _success_output(monkeypatch, module, argv):
    code, stdout, stderr = _run_main(monkeypatch, module, argv)
    assert code == 0, f"exit code {code}; stderr ends: {stderr[-800:]}"
    return json.loads(stdout)


def _error_envelope(monkeypatch, module, argv, expected_code):
    """The JSON object starting at the last stderr line that is exactly '{' (emit_error writes indent=4)."""
    code, stdout, stderr = _run_main(monkeypatch, module, argv)
    assert code == expected_code, f"exit code {code}; stderr ends: {stderr[-800:]}"
    assert stdout == '', f"stdout on an error: {stdout[-300:]!r}"
    lines = stderr.splitlines(keepends=True)
    starts = [index for index, line in enumerate(lines) if line.rstrip('\r\n') == '{']
    assert starts, stderr[-800:]
    body, _ = json.JSONDecoder().raw_decode(''.join(lines[starts[-1]:]))
    return body


def _engine_argv(model_dir, analysis_type, *extra):
    return ['invoke_ai_engine.py', '--servername', 'SRV63', '--analysistype', analysis_type,
            '--configpath', AI_CONFIG_PATH, '--modeldir', str(model_dir),
            '--serverdatajson', json.dumps(OUTPUT_SERVER_DATA), *extra]


def _predictor_argv(model_dir, analysis_type):
    return ['run_predictor.py', '--server-name', 'SRV63', '--analysis-type', analysis_type,
            '--model-dir', str(model_dir), '--config-path', AI_CONFIG_PATH,
            '--telemetrydatajson', json.dumps(OUTPUT_SERVER_DATA)]


@pytest.fixture(scope='module')
def real_outputs(trained_model_dir, tmp_path_factory):
    """What the two CLIs print, run in-process on the trained models, keyed by (kind, name).

    kind 'engine' and 'predictor' hold the stdout JSON per analysis type, ('engine', 'optional') the engine's
    Full output with the three optional keys, and kind 'envelope' the error objects: three written to stderr by
    the CLIs and two built with create_error_response (a ModelError with and without details).
    """
    work = tmp_path_factory.mktemp('pr63_outputs')
    outputs = {}
    with pytest.MonkeyPatch.context() as monkeypatch:
        for analysis_type in ANALYSIS_TYPES:
            outputs['engine', analysis_type] = _success_output(
                monkeypatch, engine_cli, _engine_argv(trained_model_dir, analysis_type))
            outputs['predictor', analysis_type] = _success_output(
                monkeypatch, predictor_cli, _predictor_argv(trained_model_dir, analysis_type))
        outputs['engine', 'optional'] = _success_output(monkeypatch, engine_cli, _engine_argv(
            trained_model_dir, 'Full', '--correlation-id', 'corr-63',
            '--remediationoutcomejson', json.dumps(REMEDIATION_OUTCOME),
            '--exportretrainpath', str(work / 'retrain-export.json')))
        outputs['envelope', 'engine-config'] = _error_envelope(monkeypatch, engine_cli, [
            'invoke_ai_engine.py', '--servername', 'SRV63', '--configpath', str(work / 'missing.json'),
            '--modeldir', str(trained_model_dir), '--serverdatajson', json.dumps(OUTPUT_SERVER_DATA)], 2)
        outputs['envelope', 'predictor-modeldir'] = _error_envelope(monkeypatch, predictor_cli, [
            'run_predictor.py', '--server-name', 'SRV63', '--model-dir', str(work / 'missing-models'),
            '--telemetrydatajson', json.dumps(OUTPUT_SERVER_DATA)], 1)
        outputs['envelope', 'predictor-json'] = _error_envelope(monkeypatch, predictor_cli, [
            'run_predictor.py', '--server-name', 'SRV63', '--model-dir', str(trained_model_dir),
            '--telemetrydatajson', 'not json'], 2)
    outputs['envelope', 'built-modelerror'] = create_error_response(
        ErrorCategory.MODEL_ERROR, 'Model not loaded', details={'model_type': 'health_prediction'},
        server_name='SRV63', analysis_type='Full')
    outputs['envelope', 'built-no-details'] = create_error_response(ErrorCategory.MODEL_ERROR, 'Model not loaded')
    # Premises of the change rows: recommendations[0] exists, and the bounded Full values lie strictly inside (0, 1),
    # so the accept rows at 0 and 1 change the value.
    for analysis_type in ANALYSIS_TYPES:
        assert outputs['engine', analysis_type]['recommendations'], analysis_type
    full = outputs['engine', 'Full']
    bounded = [full['overall_risk']['score'], full['overall_risk']['confidence']] + [
        full[key]['prediction'][name] for key, _, names in PREDICTION_RESULTS.values() for name in names]
    assert all(0 < value < 1 for value in bounded), bounded
    return outputs


@pytest.fixture(scope='module')
def contracts():
    with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
        return json.load(f)


def _changed(outputs, kind, analysis_type, path, value):
    """A deep copy of one real output with one change at path (a list of keys and indexes)."""
    document = copy.deepcopy(outputs[kind, analysis_type])
    parent = document
    for key in path[:-1]:
        parent = parent[key]
    if value is DROP:
        del parent[path[-1]]
    elif value is FROM_FULL:
        parent[path[-1]] = copy.deepcopy(outputs[kind, 'Full'][path[-1]])
    else:
        parent[path[-1]] = value
    return document


def _errors(validator, instance):
    return sorted(validator.iter_errors(instance), key=lambda e: [str(p) for p in e.absolute_path])


def _describe(errors):
    return '; '.join(f"{list(e.absolute_path)} {e.validator}: {e.message[:160]}" for e in errors)


def _assert_valid(validator, instance):
    errors = _errors(validator, instance)
    assert not errors, _describe(errors)


def _assert_rejected_at(validator, instance, path):
    """At least one error, and every error sits on the changed path or one of its parents."""
    errors = _errors(validator, instance)
    assert errors, f"the change at {path} was accepted"
    for error in errors:
        located = list(error.absolute_path)
        assert located == list(path[:len(located)]), f"error off the changed path {path}: {_describe([error])}"


def _documented_success(script):
    """The JSON block under '#### Success Response (stdout)' in the script's section of CLI-Reference.md."""
    with open(CLI_REFERENCE_PATH, 'r', encoding='utf-8') as f:
        text = f.read()
    section = text.split(f"\n## {script}\n")[1].split("\n## ")[0]
    block = re.search(r"#### Success Response \(stdout\)\n\n```json\n(.+?)```", section, re.S)
    assert block, f"no success example in the {script} section"
    return json.loads(block.group(1))


class TestOutputContracts:
    """successResponse and predictorSuccessResponse describe what the CLIs print (AR-39, AR-90).

    Real rows validate the CLIs' own stdout on trained dummy models. Change rows alter one value of a real
    output and expect an error on that path, or no error. Envelope rows check that an error object is not a
    success (the card's Proof) and is an errorResponse, whose details is an object (AR-34).
    """

    @pytest.mark.parametrize('analysis_type', ANALYSIS_TYPES)
    def test_engine_output_validates(self, real_outputs, contracts, analysis_type):
        _assert_valid(_contract_validator(contracts, 'successResponse'), real_outputs['engine', analysis_type])

    def test_engine_output_with_optional_keys_validates(self, real_outputs, contracts):
        output = real_outputs['engine', 'optional']
        assert {'correlation_id', 'remediation_outcome', 'retrain_export'} <= set(output)
        _assert_valid(_contract_validator(contracts, 'successResponse'), output)

    @pytest.mark.parametrize('analysis_type', ANALYSIS_TYPES)
    def test_predictor_output_validates(self, real_outputs, contracts, analysis_type):
        _assert_valid(_contract_validator(contracts, 'predictorSuccessResponse'),
                      real_outputs['predictor', analysis_type])

    @pytest.mark.parametrize('analysis_type, path, value', ENGINE_REJECTED)
    def test_engine_output_change_rejected(self, real_outputs, contracts, analysis_type, path, value):
        changed = _changed(real_outputs, 'engine', analysis_type, path, value)
        _assert_rejected_at(_contract_validator(contracts, 'successResponse'), changed, path)

    @pytest.mark.parametrize('analysis_type, path, value', ENGINE_ACCEPTED)
    def test_engine_output_change_accepted(self, real_outputs, contracts, analysis_type, path, value):
        changed = _changed(real_outputs, 'engine', analysis_type, path, value)
        _assert_valid(_contract_validator(contracts, 'successResponse'), changed)

    @pytest.mark.parametrize('analysis_type, path, value', PREDICTOR_REJECTED)
    def test_predictor_output_change_rejected(self, real_outputs, contracts, analysis_type, path, value):
        changed = _changed(real_outputs, 'predictor', analysis_type, path, value)
        _assert_rejected_at(_contract_validator(contracts, 'predictorSuccessResponse'), changed, path)

    @pytest.mark.parametrize('definition', ['successResponse', 'predictorSuccessResponse'])
    @pytest.mark.parametrize('envelope', ENVELOPES)
    def test_error_envelope_is_not_a_success(self, real_outputs, contracts, envelope, definition):
        """The card's Proof: an error object, a ModelError among them, is rejected by the success schemas."""
        assert _errors(_contract_validator(contracts, definition), real_outputs['envelope', envelope])

    @pytest.mark.parametrize('envelope', ENVELOPES)
    def test_error_envelope_validates_as_error(self, real_outputs, contracts, envelope):
        _assert_valid(_contract_validator(contracts, 'errorResponse'), real_outputs['envelope', envelope])

    def test_error_details_must_be_an_object(self, real_outputs, contracts):
        """AR-34: details is an object; text in its place is an error at ['details']."""
        changed = _changed(real_outputs, 'envelope', 'built-modelerror', ['details'], 'text')
        _assert_rejected_at(_contract_validator(contracts, 'errorResponse'), changed, ['details'])

    @pytest.mark.parametrize('script, definition', [
        pytest.param('invoke_ai_engine.py', 'successResponse', id='engine'),
        pytest.param('run_predictor.py', 'predictorSuccessResponse', id='predictor'),
    ])
    def test_documented_success_example_validates(self, contracts, script, definition):
        _assert_valid(_contract_validator(contracts, definition), _documented_success(script))

    def test_contract_validator_resolves_defs_refs(self):
        contracts = {"$schema": "http://json-schema.org/draft-07/schema#",
                     "$defs": {"a": {"$ref": "#/$defs/b"}, "b": {"type": "string"}}}
        validator = _contract_validator(contracts, 'a')
        assert validator.is_valid('x')
        assert not validator.is_valid(5)

    def test_contract_validator_checks_definition_meta_schema(self):
        contracts = {"$schema": "http://json-schema.org/draft-07/schema#",
                     "$defs": {"a": {"type": "string", "title": 5}}}
        with pytest.raises(jsonschema.SchemaError):
            _contract_validator(contracts, 'a')

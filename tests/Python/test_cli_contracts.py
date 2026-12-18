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
import json
import subprocess
import sys
import os
import jsonschema
from datetime import datetime

# Add src to path
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src')))

# Test constants
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SRC_DIR = os.path.abspath(os.path.join(SCRIPT_DIR, '../../src'))
PYTHON_DIR = os.path.join(SRC_DIR, 'Python')
CONFIG_DIR = os.path.join(SRC_DIR, 'config')
SCHEMA_DIR = os.path.join(CONFIG_DIR, 'schemas')
AI_CONFIG_PATH = os.path.join(CONFIG_DIR, 'ai_config.json')
AI_CONFIG_SCHEMA_PATH = os.path.join(SCHEMA_DIR, 'ai_config.schema.json')
CLI_CONTRACTS_SCHEMA_PATH = os.path.join(SCHEMA_DIR, 'cli_contracts.schema.json')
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
    """
    definition = contracts.get('$defs', {}).get(name)
    assert definition is not None, f"{name} definition not found under $defs in cli_contracts.schema.json"
    validator_cls = jsonschema.validators.validator_for(contracts)
    validator_cls.check_schema(definition)
    return validator_cls(definition)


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
        with open(AI_CONFIG_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            ai_schema = json.load(f)
        assert isinstance(ai_schema, dict), "ai_config.schema.json must be a JSON object"

        with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            contracts_schema = json.load(f)
        assert isinstance(contracts_schema, dict), "cli_contracts.schema.json must be a JSON object"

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

    @pytest.mark.parametrize('name', ['errorResponse', 'serverDataInput'])
    def test_contract_definition_exists(self, name):
        """Each definition the contract tests use is present under $defs and passes the draft-07 meta-schema."""
        with open(CLI_CONTRACTS_SCHEMA_PATH, 'r', encoding='utf-8') as f:
            contracts = json.load(f)

        _contract_validator(contracts, name)

    @pytest.mark.xfail(
        strict=True,
        raises=jsonschema.ValidationError,
        reason="AR-34: errorResponse.details is typed string while the engine emits an object "
               "(plan: fixed with AR-39/AR-90)",
    )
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
        # The AR-34 defect (details typed string, emitted as an object) is the one error allowed here.
        errors = sorted(validator.iter_errors(error_obj), key=lambda e: list(e.absolute_path))
        others = [
            e for e in errors
            if not (
                list(e.absolute_path) == ['details']
                and e.validator == 'type'
                and e.validator_value == 'string'
                and isinstance(e.instance, dict)
            )
        ]
        if others:
            pytest.fail(
                "errorResponse violations other than the AR-34 details type: "
                + "; ".join(f"{list(e.absolute_path)} {e.validator}: {e.message}" for e in others)
            )
        if errors:
            raise errors[0]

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

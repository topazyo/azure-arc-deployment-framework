"""
Resilience utilities for Azure Arc Predictive Toolkit CLI scripts.

This module provides:
- Structured error responses with consistent JSON format
- Retry logic with exponential backoff for transient failures
- Exit code constants for PowerShell integration

Contract: All error responses follow the schema defined in
src/config/schemas/cli_contracts.schema.json
"""

import json
import os
import sys
import time
import functools
import jsonschema
from datetime import datetime, timezone
from typing import Any, Callable, Dict, Optional, TypeVar
from enum import IntEnum

from .security import redact_sensitive_data


# Schema paths for validation (relative to this file's location)
_SCHEMA_DIR = os.path.normpath(
    os.path.join(os.path.dirname(__file__), '..', '..', 'config', 'schemas')
)
_AI_CONFIG_SCHEMA_PATH = os.path.join(_SCHEMA_DIR, 'ai_config.schema.json')

# The files ArcModelTrainer.save_models writes and ArcPredictor.load_models reads for each
# model type (AR-44). validate_model_directory requires every one of them.
MODEL_TYPES = ('health_prediction', 'anomaly_detection', 'failure_prediction')
MODEL_ARTIFACT_SUFFIXES = ('model', 'scaler', 'feature_importance')
REQUIRED_MODEL_ARTIFACTS = tuple(
    f"{model_type}_{suffix}.pkl"
    for model_type in MODEL_TYPES
    for suffix in MODEL_ARTIFACT_SUFFIXES
)


# Exit codes for PowerShell integration
class ExitCode(IntEnum):
    """Standard exit codes for CLI scripts.

    PowerShell callers can branch on these codes (AGENTS.md section 4 #3 permits only 0, 1 and 2):
    - 0: Success
    - 1: General error (check stderr for JSON details)
    - 2: Argument, validation or configuration error (VALIDATION_ERROR or CONFIG_ERROR)

    CONFIG_ERROR shares code 2 with VALIDATION_ERROR (AR-88, decision D-4 option A), so it is an
    alias of that member. The former codes 4 (timeout) and 5 (transient) were removed: no exit
    call or emit_error in src/Python passed either of them (AR-89).
    """
    SUCCESS = 0
    GENERAL_ERROR = 1
    VALIDATION_ERROR = 2
    CONFIG_ERROR = 2


# Error categories for structured responses
class ErrorCategory:
    """Error categories for consistent classification."""
    VALIDATION = "ValidationError"
    CONFIGURATION = "ConfigurationError"
    JSON_PARSE = "JSONParseError"
    FILE_NOT_FOUND = "FileNotFoundError"
    MODEL_ERROR = "ModelError"
    TIMEOUT = "TimeoutError"
    TRANSIENT = "TransientError"
    INTERNAL = "InternalError"


def create_error_response(
    error_type: str,
    message: str,
    details: Optional[Dict[str, Any]] = None,
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None,
    include_timestamp: bool = True,
    correlation_id: Optional[str] = None
) -> Dict[str, Any]:
    """Create a structured error response following the CLI contract schema.

    Text that looks like a secret (security.ERROR_TEXT_PATTERNS) is replaced in
    the message, details, server name and analysis type. A details value whose
    key names a secret is replaced whole.

    Args:
        error_type: Error category (use ErrorCategory constants)
        message: Human-readable error message
        details: Optional dictionary with additional error context
        server_name: Server name from input (for correlation)
        analysis_type: Analysis type from input (for correlation)
        include_timestamp: Whether to include an ISO 8601 UTC timestamp
        correlation_id: Caller's --correlation-id; added when non-empty

    Returns:
        Dictionary conforming to errorResponse schema from cli_contracts.schema.json
    """
    response: Dict[str, Any] = {
        "error": error_type,
        "message": redact_sensitive_data(message, match_only=True),
    }

    if include_timestamp:
        response["timestamp"] = datetime.now(timezone.utc).isoformat()

    if correlation_id:
        response["correlation_id"] = correlation_id

    if details:
        response["details"] = redact_sensitive_data(details, match_only=True)

    if server_name:
        response["input_servername"] = redact_sensitive_data(server_name, match_only=True)

    if analysis_type:
        response["input_analysistype"] = redact_sensitive_data(analysis_type, match_only=True)

    return response


def emit_error(
    error_type: str,
    message: str,
    exit_code: int = ExitCode.GENERAL_ERROR,
    details: Optional[Dict[str, Any]] = None,
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None,
    file=None,
    correlation_id: Optional[str] = None
) -> None:
    """Emit a structured error response and exit.

    Args:
        error_type: Error category
        message: Human-readable error message
        exit_code: Exit code for PowerShell branching
        details: Optional additional context
        server_name: Server name from input
        analysis_type: Analysis type from input
        file: Output file (default: the sys.stderr current at the call)
        correlation_id: Caller's --correlation-id; added when non-empty
    """
    response = create_error_response(
        error_type=error_type,
        message=message,
        details=details,
        server_name=server_name,
        analysis_type=analysis_type,
        correlation_id=correlation_id
    )
    print(json.dumps(response, indent=4), file=sys.stderr if file is None else file)
    sys.exit(exit_code)


# Type variable for generic retry function
T = TypeVar('T')


def retry_with_backoff(
    max_retries: int = 3,
    initial_delay: float = 1.0,
    max_delay: float = 30.0,
    backoff_factor: float = 2.0,
    retryable_exceptions: tuple = (ConnectionError, TimeoutError)
):
    """Decorator to add retry logic with exponential backoff.

    Args:
        max_retries: Maximum number of retry attempts
        initial_delay: Initial delay between retries (seconds)
        max_delay: Maximum delay between retries (seconds)
        backoff_factor: Multiplier for delay after each retry
        retryable_exceptions: Tuple of exception types that trigger retry

    Example:
        @retry_with_backoff(max_retries=3, initial_delay=1.0)
        def load_config(path):
            # May fail transiently
            ...
    """
    def decorator(func: Callable[..., T]) -> Callable[..., T]:
        @functools.wraps(func)
        def wrapper(*args, **kwargs) -> T:
            delay = initial_delay
            last_exception = None

            for attempt in range(max_retries + 1):
                try:
                    return func(*args, **kwargs)
                except retryable_exceptions as e:
                    last_exception = e
                    if attempt < max_retries:
                        # Log retry attempt (would use logger in production)
                        time.sleep(min(delay, max_delay))
                        delay *= backoff_factor
                    else:
                        raise

            # Should not reach here, but raise last exception if we do
            if last_exception:
                raise last_exception
            raise RuntimeError("Retry logic error")

        return wrapper
    return decorator


def validate_config(
    config: Dict[str, Any],
    required_key: str = "aiComponents",
    config_path: str = "config",
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None,
    schema_path: Optional[str] = _AI_CONFIG_SCHEMA_PATH,
    correlation_id: Optional[str] = None
) -> Dict[str, Any]:
    """Validate configuration has required structure.

    Performs two stages of validation:
    1. JSON Schema validation against schema_path (defaults to ai_config.schema.json).
       Pass schema_path=None to skip schema validation.
    2. Required key presence and non-emptiness check.

    Args:
        config: Loaded configuration dictionary
        required_key: Required top-level key
        config_path: Path to config file (for error messages)
        server_name: Server name for error correlation
        analysis_type: Analysis type for error correlation
        schema_path: Path to JSON Schema file for structural validation.
                     Defaults to src/config/schemas/ai_config.schema.json.
                     Pass None to skip schema validation.
        correlation_id: Caller's --correlation-id, passed to every error

    Returns:
        The value of the required key

    Raises:
        SystemExit: If validation fails
    """
    # Stage 1: JSON Schema validation. A schema that cannot be opened or
    # parsed stops here (AR-62); only schema_path=None skips this stage.
    if schema_path is not None:
        try:
            with open(schema_path, 'r', encoding='utf-8') as sf:
                schema = json.load(sf)
        except (OSError, ValueError) as error:
            emit_error(
                error_type=ErrorCategory.CONFIGURATION,
                message=(
                    "Configuration schema could not be loaded: "
                    f"{type(error).__name__}"
                ),
                exit_code=ExitCode.CONFIG_ERROR,
                details={
                    "config_path": config_path,
                    "schema_path": schema_path,
                },
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        try:
            jsonschema.validate(instance=config, schema=schema)
        except jsonschema.ValidationError as ve:
            emit_error(
                error_type=ErrorCategory.CONFIGURATION,
                message=f"Configuration failed schema validation: {ve.message}",
                exit_code=ExitCode.CONFIG_ERROR,
                details={
                    "config_path": config_path,
                    "schema_path": schema_path,
                    "schema_field": ve.json_path,
                    "validator": ve.validator,
                },
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        except jsonschema.SchemaError as se:
            emit_error(
                error_type=ErrorCategory.CONFIGURATION,
                message=f"Schema file is invalid: {se.message}",
                exit_code=ExitCode.CONFIG_ERROR,
                details={"schema_path": schema_path},
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )

    # Stage 2: Required key presence check
    if required_key not in config:
        emit_error(
            error_type=ErrorCategory.CONFIGURATION,
            message=f"Invalid configuration: missing '{required_key}' key",
            exit_code=ExitCode.CONFIG_ERROR,
            details={
                "config_path": config_path,
                "required_key": required_key,
                "available_keys": list(config.keys())
            },
            server_name=server_name,
            analysis_type=analysis_type,
            correlation_id=correlation_id
        )

    value = config[required_key]
    if not value:
        emit_error(
            error_type=ErrorCategory.CONFIGURATION,
            message=f"Configuration '{required_key}' is empty",
            exit_code=ExitCode.CONFIG_ERROR,
            details={"config_path": config_path},
            server_name=server_name,
            analysis_type=analysis_type,
            correlation_id=correlation_id
        )

    return value


def validate_model_directory(
    model_dir: str,
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None,
    exit_on_error: bool = True,
    correlation_id: Optional[str] = None
) -> bool:
    """Validate that the model directory exists and holds REQUIRED_MODEL_ARTIFACTS.

    Args:
        model_dir: Path to model directory
        server_name: Server name for error correlation
        analysis_type: Analysis type for error correlation
        exit_on_error: If True, exit on validation failure
        correlation_id: Caller's --correlation-id, passed to every error

    Returns:
        True if valid, False otherwise (only if exit_on_error=False)
    """
    if not os.path.exists(model_dir):
        if exit_on_error:
            emit_error(
                error_type=ErrorCategory.MODEL_ERROR,
                message=f"Model directory not found: {model_dir}",
                exit_code=ExitCode.CONFIG_ERROR,
                details={"model_dir": model_dir},
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        return False

    if not os.path.isdir(model_dir):
        if exit_on_error:
            emit_error(
                error_type=ErrorCategory.MODEL_ERROR,
                message=f"Model path is not a directory: {model_dir}",
                exit_code=ExitCode.CONFIG_ERROR,
                details={"model_dir": model_dir},
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        return False

    if not os.listdir(model_dir):
        if exit_on_error:
            emit_error(
                error_type=ErrorCategory.MODEL_ERROR,
                message=f"Model directory is empty: {model_dir}",
                exit_code=ExitCode.CONFIG_ERROR,
                details={"model_dir": model_dir},
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        return False

    missing = [
        name for name in REQUIRED_MODEL_ARTIFACTS
        if not os.path.isfile(os.path.join(model_dir, name))
    ]
    if missing:
        if exit_on_error:
            emit_error(
                error_type=ErrorCategory.MODEL_ERROR,
                message=(
                    "Model directory is missing required artifacts: "
                    + ", ".join(missing)
                ),
                exit_code=ExitCode.CONFIG_ERROR,
                details={"model_dir": model_dir, "missing_artifacts": missing},
                server_name=server_name,
                analysis_type=analysis_type,
                correlation_id=correlation_id
            )
        return False

    return True

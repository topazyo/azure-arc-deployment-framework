"""
Resilience utilities for Azure Arc Predictive Toolkit CLI scripts.

This module provides:
- Structured error responses with consistent JSON format
- Configurable timeout handling for long-running operations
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
import signal
import jsonschema
from datetime import datetime, timezone
from typing import Any, Callable, Dict, Optional, TypeVar, Union
from enum import IntEnum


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
        "message": message,
    }

    if include_timestamp:
        response["timestamp"] = datetime.now(timezone.utc).isoformat()

    if correlation_id:
        response["correlation_id"] = correlation_id

    if details:
        response["details"] = details

    if server_name:
        response["input_servername"] = server_name

    if analysis_type:
        response["input_analysistype"] = analysis_type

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


def emit_error_no_exit(
    error_type: str,
    message: str,
    details: Optional[Dict[str, Any]] = None,
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None,
    file=sys.stdout
) -> Dict[str, Any]:
    """Emit a structured error response without exiting.

    Useful for scripts that return error JSON on stdout (like run_predictor.py).

    Returns:
        The error response dictionary
    """
    response = create_error_response(
        error_type=error_type,
        message=message,
        details=details,
        server_name=server_name,
        analysis_type=analysis_type
    )
    print(json.dumps(response, indent=4), file=file, flush=True)
    return response


# Type variable for generic retry function
T = TypeVar('T')


class TimeoutException(Exception):
    """Raised when an operation times out."""
    pass


class TransientException(Exception):
    """Raised for transient errors that may succeed on retry."""
    pass


def with_timeout(seconds: int, error_message: Optional[str] = None):
    """Decorator to add timeout handling to a function.

    Args:
        seconds: Maximum execution time in seconds
        error_message: Custom error message (default: generic timeout message)

    Note:
        On Windows, signal-based timeout is not available. This decorator
        will skip timeout enforcement on Windows but log a warning.
    """
    def decorator(func: Callable[..., T]) -> Callable[..., T]:
        @functools.wraps(func)
        def wrapper(*args, **kwargs) -> T:
            # Check if we're on Windows (signal.SIGALRM not available)
            if not hasattr(signal, 'SIGALRM'):
                # On Windows, we can't use signal-based timeout
                # Just execute without timeout (log warning in production)
                return func(*args, **kwargs)

            def timeout_handler(signum, frame):
                msg = error_message or f"Operation timed out after {seconds} seconds"
                raise TimeoutException(msg)

            # Set the timeout handler
            old_handler = signal.signal(signal.SIGALRM, timeout_handler)
            signal.alarm(seconds)

            try:
                result = func(*args, **kwargs)
            finally:
                # Cancel the alarm and restore the old handler
                signal.alarm(0)
                signal.signal(signal.SIGALRM, old_handler)

            return result
        return wrapper
    return decorator


def retry_with_backoff(
    max_retries: int = 3,
    initial_delay: float = 1.0,
    max_delay: float = 30.0,
    backoff_factor: float = 2.0,
    retryable_exceptions: tuple = (TransientException, ConnectionError, TimeoutError)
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


def safe_json_loads(
    json_string: str,
    param_name: str = "JSON input",
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None
) -> Union[Dict[str, Any], None]:
    """Safely parse JSON with structured error handling.

    Args:
        json_string: JSON string to parse
        param_name: Name of the parameter (for error messages)
        server_name: Server name for error correlation
        analysis_type: Analysis type for error correlation

    Returns:
        Parsed JSON as dictionary, or None if parsing failed
        (error is emitted to stderr)

    Raises:
        SystemExit: If JSON parsing fails
    """
    try:
        return json.loads(json_string)
    except json.JSONDecodeError as e:
        emit_error(
            error_type=ErrorCategory.JSON_PARSE,
            message=f"Invalid JSON in {param_name}: {str(e)}",
            exit_code=ExitCode.VALIDATION_ERROR,
            details={
                "param_name": param_name,
                "error_position": e.pos,
                "error_line": e.lineno,
                "error_column": e.colno
            },
            server_name=server_name,
            analysis_type=analysis_type
        )
        return None  # Never reached due to sys.exit


def safe_file_read(
    file_path: str,
    description: str = "file",
    server_name: Optional[str] = None,
    analysis_type: Optional[str] = None
) -> Union[str, None]:
    """Safely read a file with structured error handling.

    Args:
        file_path: Path to the file
        description: Description of the file (for error messages)
        server_name: Server name for error correlation
        analysis_type: Analysis type for error correlation

    Returns:
        File contents as string, or None if reading failed

    Raises:
        SystemExit: If file reading fails
    """
    if not os.path.exists(file_path):
        emit_error(
            error_type=ErrorCategory.FILE_NOT_FOUND,
            message=f"{description} not found at: {file_path}",
            exit_code=ExitCode.CONFIG_ERROR,
            details={"path": file_path},
            server_name=server_name,
            analysis_type=analysis_type
        )
        return None

    try:
        with open(file_path, 'r') as f:
            return f.read()
    except IOError as e:
        emit_error(
            error_type=ErrorCategory.INTERNAL,
            message=f"Failed to read {description}: {str(e)}",
            exit_code=ExitCode.GENERAL_ERROR,
            details={"path": file_path, "io_error": str(e)},
            server_name=server_name,
            analysis_type=analysis_type
        )
        return None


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

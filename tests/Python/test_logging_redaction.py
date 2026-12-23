"""AR-110: loggers from get_logger redact secrets in a record's message, traceback and stack text."""
import ast
import io
import logging
import re
from pathlib import Path

import pytest

from src.Python.analysis.pattern_analyzer import PatternAnalyzer
from src.Python.analysis.RootCauseAnalyzer import (
    RootCauseAnalyzer, SimpleRCAEstimator, SimpleRCAExplainer)
from src.Python.analysis.telemetry_processor import TelemetryProcessor
from src.Python.common.logging_config import get_logger
from src.Python.common.security import REDACTED_VALUE, SensitiveDataFilter

REPO = Path(__file__).resolve().parents[2]
SECRET = "not-a-real-key"  # short, so only the AccountKey= pattern matches it
CONNECTION = f"Name=demo;AccountKey={SECRET};Suffix=example"
REDACTED_CONNECTION = f"Name=demo;{REDACTED_VALUE};Suffix=example"


@pytest.fixture
def written():
    """Two root handlers; returns a function that gives the text both of them wrote."""
    root = logging.getLogger()
    handlers = [logging.StreamHandler(io.StringIO()) for _ in range(2)]
    level = root.level
    root.setLevel(logging.INFO)
    for handler in handlers:
        handler.setFormatter(logging.Formatter("%(message)s"))
        root.addHandler(handler)

    def text():
        first, second = (handler.stream.getvalue() for handler in handlers)
        assert first == second
        return first

    yield text
    root.setLevel(level)
    for handler in handlers:
        root.removeHandler(handler)


SITE = "test_logging_redaction.py:LINE"
NOTE = f"[log message or arguments omitted: formatting failed at {SITE}]"


def hide_line_number(text):
    return re.sub(r"(test_logging_redaction\.py:)[1-9]\d*\]", r"\1LINE]", text)


class Unprintable:
    def __str__(self):
        raise RuntimeError("no text")

    __repr__ = __str__


def test_get_logger_redacts_connection_string(written):
    get_logger("redaction").info(f"conn {CONNECTION}")
    assert written() == f"conn {REDACTED_CONNECTION}\n"


@pytest.mark.parametrize("argument, expected", [
    (CONNECTION, REDACTED_CONNECTION),
    (ValueError(CONNECTION), REDACTED_CONNECTION),
    ([CONNECTION], f"['{REDACTED_CONNECTION}']"),
    ({"c": CONNECTION}, f"{{'c': '{REDACTED_CONNECTION}'}}"),
], ids=["string", "exception", "list", "dict"])
def test_arguments_of_any_type_are_redacted(written, argument, expected):
    get_logger("redaction").info("conn %s", argument)
    assert written() == f"conn {expected}\n"


def test_secret_split_between_message_and_argument_is_redacted(written, capsys):
    get_logger("redaction").info("AccountKey=%s; done", SECRET)
    assert written() == f"{REDACTED_VALUE}; done\n"
    assert SECRET not in capsys.readouterr().err


def test_traceback_is_redacted_and_still_readable(written):
    def failing_step():
        raise ValueError(CONNECTION)
    try:
        failing_step()
    except ValueError:
        get_logger("redaction").error("step failed", exc_info=True)
    text = written()
    assert SECRET not in text
    assert text.startswith("step failed\nTraceback (most recent call last):\n")
    assert "in failing_step" in text
    assert text.endswith(f"ValueError: {REDACTED_CONNECTION}\n")


def test_chained_exception_is_redacted(written):
    try:
        try:
            raise ValueError(CONNECTION)
        except ValueError as error:
            raise RuntimeError("step failed") from error
    except RuntimeError:
        get_logger("redaction").exception("stopped")
    text = written()
    assert SECRET not in text
    assert f"ValueError: {REDACTED_CONNECTION}\n" in text
    assert text.endswith("RuntimeError: step failed\n")


def test_raw_exception_is_removed_from_the_record():
    """A formatter that builds its own traceback text would write it unredacted."""
    error = ValueError(CONNECTION)
    record = logging.LogRecord("n", logging.ERROR, "", 0, "m", (), (ValueError, error, None))
    SensitiveDataFilter().filter(record)
    assert record.exc_info is None
    assert record.exc_text == f"ValueError: {REDACTED_CONNECTION}"


@pytest.mark.parametrize("exc_info", [(ValueError,), (ValueError, "text", None)], ids=["short tuple", "text value"])
def test_malformed_exc_info_does_not_raise(written, exc_info):
    get_logger("redaction").error("m", exc_info=exc_info)
    assert hide_line_number(written()) == f"m\n[traceback omitted: formatting failed at {SITE}]\n"


def test_traceback_text_already_on_the_record_is_redacted():
    record = logging.LogRecord("n", logging.ERROR, "", 0, "m", (), None)
    record.exc_text = f"ValueError: {CONNECTION}"
    assert SensitiveDataFilter().filter(record) is True
    assert record.exc_text == f"ValueError: {REDACTED_CONNECTION}"


def test_stack_text_is_redacted():
    record = logging.LogRecord("n", logging.ERROR, "", 0, "m", (), None, sinfo=f"Stack: {CONNECTION}")
    SensitiveDataFilter().filter(record)
    assert record.stack_info == f"Stack: {REDACTED_CONNECTION}"


@pytest.mark.parametrize("message, arguments, expected", [
    ("a %s b %s", (SECRET,), f"a %s b %s {NOTE}\n"),
    ("a %(b)s", ({"c": SECRET},), f"a %(b)s {NOTE}\n"),
    ("a %s", (Unprintable(),), f"a %s {NOTE}\n"),
    (Unprintable(), (), f"{NOTE}\n"),
    (f"{CONNECTION} %s %s", (1,), f"{REDACTED_CONNECTION} %s %s {NOTE}\n"),
], ids=["too few arguments", "missing key", "unprintable argument", "unprintable message", "secret in template"])
def test_record_that_cannot_be_formatted_does_not_raise_or_leak(written, capsys, message, arguments, expected):
    get_logger("redaction").info(message, *arguments)
    assert hide_line_number(written()) == expected
    assert SECRET not in capsys.readouterr().err


@pytest.mark.parametrize("message, arguments, expected", [
    ("trained %d models in %.1f s", (3, 2.04), "trained 3 models in 2.0 s\n"),
    ("cpu at 100%", (), "cpu at 100%\n"),
    ("run 01234567-89ab-cdef-0123-456789abcdef", (), "run 01234567-89ab-cdef-0123-456789abcdef\n"),
], ids=["numbers", "percent sign", "dashed guid"])
def test_ordinary_message_unchanged(written, message, arguments, expected):
    get_logger("redaction").info(message, *arguments)
    assert written() == expected


def test_get_logger_attaches_one_filter():
    get_logger("redaction.once")
    logger = get_logger("redaction.once")
    assert [type(f) for f in logger.filters] == [SensitiveDataFilter]


@pytest.mark.parametrize("component", [
    PatternAnalyzer, TelemetryProcessor, RootCauseAnalyzer, SimpleRCAEstimator, SimpleRCAExplainer])
def test_analysis_logger_redacts(written, component):
    logger = component({}).logger
    logger.info(f"conn {CONNECTION}")
    assert written().endswith(f"conn {REDACTED_CONNECTION}\n")


def bypasses_get_logger(node):
    """True for the common ways to get, make or use a logger without the filter."""
    direct = {"debug", "info", "warning", "warn", "error", "critical", "exception", "log", "root"}
    if isinstance(node, ast.Attribute):
        on_logging = isinstance(node.value, ast.Name) and node.value.id == "logging"
        return node.attr in {"getLogger", "getChild"} or (on_logging and node.attr in direct)
    if isinstance(node, ast.Call):
        return isinstance(node.func, ast.Attribute) and node.func.attr == "Logger"
    if isinstance(node, ast.Import):  # another name for logging would hide the calls above
        return any(name.name == "logging" and name.asname for name in node.names)
    if isinstance(node, ast.ImportFrom) and node.module == "logging":
        return any(name.name in direct | {"getLogger", "Logger", "*"} for name in node.names)
    return False


@pytest.mark.parametrize("code, expected", [
    ("logging.getLogger('x')", True),
    ("get_logger('x').getChild('y')", True),
    ("logging.warning('x')", True),
    ("logging.Logger('x')", True),
    ("from logging import getLogger", True),
    ("import logging as lg", True),
    ("import logging", False),
    ("def f(logger: logging.Logger): logger.warning('x')", False),
    ("get_logger('x').info('y')", False),
    ("logging.StreamHandler()", False),
])
def test_bypass_check_itself(code, expected):
    assert any(map(bypasses_get_logger, ast.walk(ast.parse(code)))) is expected


def test_framework_code_gets_its_loggers_from_get_logger():
    source = REPO / "src" / "Python"
    found = {path.relative_to(source).as_posix() for path in source.rglob("*.py")
             if any(map(bypasses_get_logger, ast.walk(ast.parse(path.read_text(encoding="utf-8")))))}
    assert found == {"common/logging_config.py"}

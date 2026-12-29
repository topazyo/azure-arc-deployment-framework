"""Each .py file in src/Python loads when the two command-line entry points are imported (AR-84, AR-109)."""
import json
import subprocess
import sys
from pathlib import Path

SRC_DIR = Path(__file__).resolve().parents[2] / "src"

# Runs in a new process: other tests import modules directly, which would count them as loaded here.
PRINT_LOADED_FILES = """
import json
import sys
from pathlib import Path

src = Path(sys.argv[1])
sys.path.insert(0, str(src))
import Python.invoke_ai_engine
import Python.run_predictor

files = [Path(module.__file__).resolve() for module in list(sys.modules.values()) if getattr(module, "__file__", None)]
print(json.dumps([path.relative_to(src).as_posix() for path in files if path.is_relative_to(src)]))
"""


def test_every_source_file_loads_with_the_entry_points():
    child = subprocess.run(
        [sys.executable, "-c", PRINT_LOADED_FILES, str(SRC_DIR)], capture_output=True, text=True, timeout=120
    )
    assert child.returncode == 0, child.stderr
    on_disk = {path.relative_to(SRC_DIR).as_posix() for path in (SRC_DIR / "Python").rglob("*.py")}
    assert set(json.loads(child.stdout)) == on_disk

"""The package and module metadata names the real owner and repository (AR-129)."""

import ast
import re
from pathlib import Path

import pytest

import Python

REPO_ROOT = Path(__file__).resolve().parents[2]
SETUP_PY = REPO_ROOT / "setup.py"
MANIFEST = REPO_ROOT / "src" / "Powershell" / "AzureArcFramework.psd1"
PACKAGE_INIT = REPO_ROOT / "src" / "Python" / "__init__.py"

OWNER = "topazyo"
REPO_URL = "https://github.com/topazyo/azure-arc-deployment-framework"
PLACEHOLDERS = ("example.com", "project-owner", "Your Company", "Your Name")
METADATA_FILES = [SETUP_PY, MANIFEST, PACKAGE_INIT]


def _setup_keywords() -> dict:
    """Return the keyword arguments of the setup() call as syntax nodes, without running setup.py."""
    for node in ast.walk(ast.parse(SETUP_PY.read_bytes(), filename=str(SETUP_PY))):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "setup":
            return {keyword.arg: keyword.value for keyword in node.keywords}
    raise AssertionError("setup() call not found in setup.py")


def _manifest_values(key: str) -> list:
    """Return the value of each whole line of the module manifest that reads: key = 'value'."""
    text = MANIFEST.read_text(encoding="utf-8")
    return re.findall(rf"^\s*{key} = '([^']*)'$", text, flags=re.MULTILINE)


def _license_copyright() -> str:
    """Return the copyright line of LICENSE."""
    lines = (REPO_ROOT / "LICENSE").read_text(encoding="utf-8").splitlines()
    (line,) = [line for line in lines if line.startswith("Copyright ")]
    return line


@pytest.mark.parametrize("path", METADATA_FILES, ids=lambda path: path.name)
def test_no_placeholder_metadata(path):
    text = path.read_text(encoding="utf-8").lower()
    assert [word for word in PLACEHOLDERS if word.lower() in text] == []


@pytest.mark.parametrize("path", METADATA_FILES, ids=lambda path: path.name)
def test_no_email_address(path):
    assert re.findall(r"[\w.+-]+@[\w-]+\.[\w.-]+", path.read_text(encoding="utf-8")) == []


def test_github_urls_point_at_the_repository():
    text = "\n".join(path.read_text(encoding="utf-8") for path in METADATA_FILES)
    urls = re.findall(r"https?://(?:www\.)?github\.com/[^\s'\"]*", text, flags=re.IGNORECASE)
    assert [url for url in urls if not f"{url}/".startswith(f"{REPO_URL}/")] == []


@pytest.mark.parametrize("key, expected", [("author", OWNER), ("url", REPO_URL)], ids=["author", "url"])
def test_setup_names_the_owner_and_repository(key, expected):
    assert ast.literal_eval(_setup_keywords()[key]) == expected


@pytest.mark.parametrize("key", ["author_email", "maintainer_email"])
def test_setup_publishes_no_email(key):
    assert key not in _setup_keywords()


@pytest.mark.parametrize(
    "key, expected",
    [
        ("Author", OWNER),
        ("CompanyName", OWNER),
        ("LicenseUri", f"{REPO_URL}/blob/main/LICENSE"),
        ("ProjectUri", REPO_URL),
    ],
    ids=["Author", "CompanyName", "LicenseUri", "ProjectUri"],
)
def test_manifest_names_the_owner_and_repository(key, expected):
    assert _manifest_values(key) == [expected]


def test_manifest_copyright_is_the_license_line():
    assert _manifest_values("Copyright") == [_license_copyright()]


def test_python_package_names_the_owner():
    assert Python.__author__ == OWNER


@pytest.mark.parametrize("name", ["__email__", "PACKAGE_INFO"])
def test_python_package_drops_placeholder_names(name):
    assert not hasattr(Python, name)

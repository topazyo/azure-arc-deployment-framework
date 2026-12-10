"""GitHub Actions references under .github are pinned to full commit SHAs (AR-122, PR-73).

The workflows are read with a line scan, not a YAML parser, so the check adds no dependency.
A loose detector finds lines that hold a ``uses`` key, bare or quoted, in any letter case,
with a space before the colon or inside a flow mapping or sequence; a strict pattern then accepts only
``uses: <ref> # <version tag>`` on one line. A detected line the strict pattern does not
recognise is reported, so such a spelling fails the test instead of being skipped. Out of
scope: a key spelled with YAML escapes or as an explicit ``? uses`` key, and a ``uses`` value
supplied through a YAML anchor elsewhere in the file (the ``*alias`` line itself is reported
as unrecognised).

Accepted references:
- ``owner/repo[/path]@<40 lowercase hex>`` followed by ``# v<major>[.<minor>[.<patch>]]``;
- ``./.github/...`` local actions without a ``..`` segment, whose files this scan also reads;
- ``docker://<image>@sha256:<64 lowercase hex>``.
"""
from __future__ import annotations

import re
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
GITHUB_DIR = REPO_ROOT / ".github"
WORKFLOW_FILES = sorted((GITHUB_DIR / "workflows").glob("*.y*ml"))

# A `uses` key: bare, quoted, capitalised, with a space before the colon, or inside a flow mapping or sequence.
USES_KEY = re.compile(r"""(?:^|[\s{\[,])["']?uses["']?[ \t]*:""", re.IGNORECASE)
# The one accepted line form: optional list dash, `uses:`, one value, optional ` # comment`.
USES_LINE = re.compile(
    r"""[ ]*(?:-[ ]+)?uses:[ ]+(?P<value>"[A-Za-z0-9_./:@-]+"|'[A-Za-z0-9_./:@-]+'|[A-Za-z0-9_./:@-]+)"""
    r"""(?:[ ]+(?P<comment>#.*))?"""
)
ACTION_REF = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}")
DOCKER_REF = re.compile(r"docker://[^\s@]+@sha256:[0-9a-f]{64}")
VERSION_COMMENT = re.compile(r"# v\d+(?:\.\d+){0,2}")
TOP_PERMISSIONS = re.compile(r"permissions:[ \t]*(?P<inline>[^#\s][^#]*?)?[ \t]*(?:#.*)?")
PERMISSION_ENTRY = re.compile(r"\s+(?P<key>[A-Za-z-]+):[ \t]*(?P<value>[^#\s]+)[ \t]*(?:#.*)?")

REF_PROBLEM = "not owner/repo[/path]@<40 lowercase hex commit SHA>"
UNRECOGNISED = "unrecognised uses line (write `uses: <ref> # <version tag>` on one line)"


def yaml_files(github_dir: Path) -> list[Path]:
    """Every .yml and .yaml file under ``github_dir``, recursively (workflows and action metadata)."""
    if not github_dir.is_dir():
        raise FileNotFoundError(f"no .github directory at {github_dir}")
    return sorted(p for p in github_dir.rglob("*") if p.is_file() and p.suffix in (".yml", ".yaml"))


def uses_lines(text: str) -> list[tuple[int, str]]:
    """(line number, line) for each line USES_KEY matches, skipping full-line comments."""
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        if USES_KEY.search(line):
            found.append((number, line))
    return found


def ref_problem(ref: str) -> str | None:
    """The problem with an action reference, or None when it is pinned to a full commit SHA."""
    if ACTION_REF.fullmatch(ref):
        return None
    return REF_PROBLEM


def line_problem(line: str) -> str | None:
    """The problem with one ``uses`` line, or None when it is accepted."""
    match = USES_LINE.fullmatch(line)
    if match is None:
        return UNRECOGNISED
    ref = match.group("value")
    if ref[0] in "\"'":
        ref = ref[1:-1]
    if ref.startswith("./.github/") and ".." not in ref.split("/"):
        return None
    if ref.startswith("docker://"):
        if DOCKER_REF.fullmatch(ref):
            return None
        return "docker reference not pinned by sha256 digest"
    problem = ref_problem(ref)
    if problem is not None:
        return problem
    comment = match.group("comment")
    if comment is None:
        return "missing `# v<version>` comment naming the release the SHA points to"
    if not VERSION_COMMENT.fullmatch(comment):
        return "comment is not a version tag (`# v<major>[.<minor>[.<patch>]]`)"
    return None


def scan_text(text: str) -> list[tuple[int, str, str]]:
    """(line number, line, problem) for each line uses_lines returns that line_problem does not accept."""
    problems = []
    for number, line in uses_lines(text):
        problem = line_problem(line)
        if problem is not None:
            problems.append((number, line, problem))
    return problems


def top_level_permissions(text: str) -> dict[str, str] | str | None:
    """The workflow-level ``permissions`` block: a dict of scopes, the inline value, or None when absent."""
    lines = text.splitlines()
    for index, line in enumerate(lines):
        match = TOP_PERMISSIONS.fullmatch(line)
        if match is None:
            continue
        if match.group("inline"):
            return match.group("inline").strip()
        block: dict[str, str] = {}
        for following in lines[index + 1:]:
            if not following.strip() or following.lstrip().startswith("#"):
                continue
            if not following[:1].isspace():
                break
            entry = PERMISSION_ENTRY.fullmatch(following)
            if entry is None:
                return f"unrecognised permissions line: {following.strip()}"
            block[entry.group("key")] = entry.group("value")
        return block
    return None


# --- Repository rows -------------------------------------------------------------------------


def test_all_actions_pinned_to_full_sha():
    files = yaml_files(GITHUB_DIR)
    names = {p.relative_to(GITHUB_DIR).as_posix() for p in files}
    assert {"workflows/ci.yml", "workflows/security.yml"} <= names
    found = 0
    problems = []
    for path in files:
        text = path.read_text(encoding="utf-8")
        found += len(uses_lines(text))
        rel = path.relative_to(REPO_ROOT).as_posix()
        problems += [f"{rel}:{number}: {problem}: {line.strip()}" for number, line, problem in scan_text(text)]
    assert found >= 10, f"only {found} uses lines found under {GITHUB_DIR}"
    assert problems == []


@pytest.mark.parametrize("name", ["ci.yml", "security.yml"])
def test_scan_reaches_both_workflows(name):
    text = (GITHUB_DIR / "workflows" / name).read_text(encoding="utf-8")
    assert uses_lines(text), f"no uses lines found in {name}"


def test_workflow_files_include_ci_and_security():
    assert {"ci.yml", "security.yml"} <= {p.name for p in WORKFLOW_FILES}


@pytest.mark.parametrize("workflow", WORKFLOW_FILES, ids=lambda p: p.name)
def test_workflows_top_level_permissions_contents_read(workflow):
    assert top_level_permissions(workflow.read_text(encoding="utf-8")) == {"contents": "read"}


def test_dependabot_updates_github_actions_weekly():
    path = GITHUB_DIR / "dependabot.yml"
    assert path.is_file(), f"missing {path}"
    lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines()]
    assert "version: 2" in lines
    assert '- package-ecosystem: "github-actions"' in lines
    assert 'directory: "/"' in lines
    assert 'interval: "weekly"' in lines


# --- Checker rows ----------------------------------------------------------------------------

SHA = "0123456789abcdef0123456789abcdef01234567"
DIGEST = "0123456789abcdef" * 4
PLAIN = f"        uses: actions/checkout@{SHA} # v6.1.0"

ACCEPTED = {
    "plain": PLAIN,
    "list-item": f"      - uses: actions/checkout@{SHA} # v6.1.0",
    "subpath": f"        uses: github/codeql-action/init@{SHA} # v3.28.0",
    "reusable-workflow": f"    uses: octo-org/shared/.github/workflows/ci.yml@{SHA} # v1.0.0",
    "quoted-double": f'        uses: "actions/checkout@{SHA}" # v6.1.0',
    "quoted-single": f"        uses: 'actions/checkout@{SHA}' # v6.1.0",
    "local": "        uses: ./.github/actions/setup",
    "docker-digest": f"        uses: docker://alpine@sha256:{DIGEST}",
    "comment-major-only": f"        uses: actions/checkout@{SHA} # v6",
    "comment-dependabot": f"        uses: actions/checkout@{SHA} # v7.0.1",
    "owner-mixed-case": f"        uses: Azure/login@{SHA} # v2.3.0",
}

# Each rejected line names the rule that must reject it; the rows built from PLAIN change one thing.
REJECTED = {
    "tag-only": (PLAIN.replace(f"@{SHA}", "@v6"), REF_PROBLEM),
    "short-sha": (PLAIN.replace(SHA, SHA[:7]), REF_PROBLEM),
    "sha-39": (PLAIN.replace(SHA, SHA[:39]), REF_PROBLEM),
    "sha-41": (PLAIN.replace(SHA, SHA + "0"), REF_PROBLEM),
    "sha-upper": (PLAIN.replace(SHA, SHA.upper()), REF_PROBLEM),
    "sha-trailing-char": (PLAIN.replace(SHA, SHA + "x"), REF_PROBLEM),
    "double-at-tail": (PLAIN.replace(f"@{SHA}", f"@v1/x@{SHA}"), REF_PROBLEM),
    "double-at-path": (PLAIN.replace("actions/checkout@", "actions/checkout/x@v1@"), REF_PROBLEM),
    "no-owner": (PLAIN.replace("actions/checkout@", "checkout@"), REF_PROBLEM),
    "local-outside-github": ("        uses: ./tools/my-action", REF_PROBLEM),
    "local-dotdot": ("        uses: ./.github/../tools/my-action", REF_PROBLEM),
    "no-comment": (PLAIN.replace(" # v6.1.0", ""), "missing"),
    "comment-not-version": (PLAIN.replace("# v6.1.0", "# main"), "not a version tag"),
    "comment-empty": (PLAIN.replace("# v6.1.0", "#"), "not a version tag"),
    "trailing-space": (PLAIN + " ", "not a version tag"),
    "comment-no-space": (PLAIN.replace(" # v6.1.0", "#v6.1.0"), UNRECOGNISED),
    "docker-tag": ("        uses: docker://alpine:3.20", "sha256"),
    "docker-digest-63": (f"        uses: docker://alpine@sha256:{DIGEST[:63]}", "sha256"),
    "empty-value": ("        uses:", UNRECOGNISED),
    "block-scalar": ("        uses: >-", UNRECOGNISED),
    "alias": ("        uses: *pin", UNRECOGNISED),
    "flow-mapping": (f"      - {{uses: actions/checkout@{SHA}}}", UNRECOGNISED),
}


@pytest.mark.parametrize("line", ACCEPTED.values(), ids=ACCEPTED.keys())
def test_line_accepted(line):
    assert line_problem(line) is None


@pytest.mark.parametrize(("line", "reason"), REJECTED.values(), ids=REJECTED.keys())
def test_line_rejected(line, reason):
    problem = line_problem(line)
    assert problem is not None
    assert reason in problem


def test_ref_rejects_trailing_newline():
    # Python's `$` also matches before a final newline; the reference must end at the SHA.
    assert ref_problem(f"actions/checkout@{SHA}\n") == REF_PROBLEM


SCAN_FLAGGED = {
    "list-item-unpinned": "      - uses: actions/checkout@v6",
    "quoted-key": '      - "uses": actions/checkout@v6',
    "space-before-colon": "        uses : actions/checkout@v6",
    "flow-mapping": "      - {name: x, uses: actions/checkout@v6}",
    "flow-sequence": "    steps: [uses: actions/checkout@v6]",
    "key-capitalised": "        Uses: actions/checkout@v6",
    "tab-after-colon": "        uses:\tactions/checkout@v6",
    "unpinned-with-comment": "      - uses: actions/checkout@v6 # v6.1.0",
}


@pytest.mark.parametrize("line", SCAN_FLAGGED.values(), ids=SCAN_FLAGGED.keys())
def test_scan_text_flags(line):
    problems = scan_text(f"steps:\n{line}\n")
    assert [(number, text) for number, text, _ in problems] == [(2, line)]


def test_scan_text_skips_comment_lines():
    text = "steps:\n      # uses: actions/checkout@v6\n#uses: actions/checkout@v6\n"
    assert uses_lines(text) == []
    assert scan_text(text) == []


def test_scan_text_crlf_pinned_is_clean():
    text = f"steps:\r\n      - uses: actions/checkout@{SHA} # v6.1.0\r\n"
    assert len(uses_lines(text)) == 1
    assert scan_text(text) == []


def test_yaml_files_recurses(tmp_path):
    github = tmp_path / ".github"
    for rel in ("workflows/a.yml", "actions/setup/action.yaml", "dependabot.yml", "CODEOWNERS"):
        (github / rel).parent.mkdir(parents=True, exist_ok=True)
        (github / rel).write_text("x: 1\n", encoding="utf-8")
    names = [p.relative_to(github).as_posix() for p in yaml_files(github)]
    assert names == ["actions/setup/action.yaml", "dependabot.yml", "workflows/a.yml"]


def test_yaml_files_requires_github_dir(tmp_path):
    with pytest.raises(FileNotFoundError):
        yaml_files(tmp_path / ".github")


PERMISSION_TEXTS = {
    "exact": (
        "on: push\npermissions:\n  contents: read\njobs:\n  a:\n    permissions:\n      pull-requests: read\n",
        {"contents": "read"},
    ),
    "two-keys": (
        "permissions:\n  contents: read\n  pull-requests: write\njobs:\n",
        {"contents": "read", "pull-requests": "write"},
    ),
    "blank-line-then-extra-key": (
        "permissions:\n  contents: read\n\n  actions: write\njobs:\n",
        {"contents": "read", "actions": "write"},
    ),
    "comment-then-extra-key": (
        "permissions:\n  contents: read\n  # note\n  actions: write\njobs:\n",
        {"contents": "read", "actions": "write"},
    ),
    "comment-line-only": ("permissions:\n  # least privilege\n  contents: read\njobs:\n", {"contents": "read"}),
    "contents-write": ("permissions:\n  contents: write\njobs:\n", {"contents": "write"}),
    "quoted-key": (
        'permissions:\n  contents: read\n  "actions": write\njobs:\n',
        'unrecognised permissions line: "actions": write',
    ),
    "job-level-only": ("jobs:\n  a:\n    permissions:\n      contents: read\n", None),
    "inline-read-all": ("permissions: read-all\njobs:\n", "read-all"),
    "inline-empty": ("permissions: {}\njobs:\n", "{}"),
}


@pytest.mark.parametrize(("text", "expected"), PERMISSION_TEXTS.values(), ids=PERMISSION_TEXTS.keys())
def test_top_level_permissions_parse(text, expected):
    assert top_level_permissions(text) == expected

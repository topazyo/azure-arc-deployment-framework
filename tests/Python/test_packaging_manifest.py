"""Packaging hygiene checks for MANIFEST.in and tracked build metadata."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]


def _recursive_include_dirs(manifest: Path) -> list[str]:
    """Return the directory argument of every recursive-include line."""
    dirs: list[str] = []
    for line in manifest.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] == "recursive-include":
            dirs.append(parts[1])
    return dirs


def test_manifest_dirs_match_tracked_casing() -> None:
    manifest = REPO_ROOT / "MANIFEST.in"
    directories = _recursive_include_dirs(manifest)
    assert directories, "MANIFEST.in has no recursive-include lines"
    for directory in directories:
        current = REPO_ROOT
        for component in directory.split("/"):
            on_disk = os.listdir(current)
            assert component in on_disk, (
                f"MANIFEST.in directory {directory!r}: component {component!r} "
                f"not found with exact case in {current} (found: {sorted(on_disk)})"
            )
            current = current / component


def test_no_build_metadata_tracked() -> None:
    result = subprocess.run(
        ["git", "ls-files"],
        cwd=REPO_ROOT,
        check=True,
        capture_output=True,
        text=True,
    )
    offenders = [
        path
        for path in result.stdout.splitlines()
        if any(part.endswith(".egg-info") for part in path.split("/")[:-1])
    ]
    assert not offenders, f"build metadata tracked in git: {offenders}"

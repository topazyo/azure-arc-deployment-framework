"""Check the reporting channel that SECURITY.md gives."""

import re
from pathlib import Path

POLICY = Path(__file__).resolve().parents[2] / "SECURITY.md"
ADVISORY_FORM = "https://github.com/topazyo/azure-arc-deployment-framework/security/advisories/new"


def test_security_md_has_no_placeholder_contact():
    text = POLICY.read_text(encoding="utf-8")
    assert "@" not in text
    assert "placeholder" not in text.lower()


def test_security_md_links_only_the_advisory_form():
    urls = re.findall(r"https?://[^\s)]+", POLICY.read_text(encoding="utf-8"))
    assert urls == [ADVISORY_FORM], "a link that is not a reporting channel needs this test updated"

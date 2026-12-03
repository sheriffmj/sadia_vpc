import sys
from pathlib import Path

# Let the tests import the script from the scripts/ folder
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from check_action_pins import find_unpinned, is_pinned, parse_uses

FULL_SHA = "ed142fd0673e97e23eac54620cfb913e5ce36c25"


# --- is_pinned ---

def test_short_tag_is_not_pinned():
    assert is_pinned("v4") is False


def test_version_tag_is_not_pinned():
    assert is_pinned("v4.1.0") is False


def test_full_sha_is_pinned():
    assert is_pinned(FULL_SHA) is True


def test_short_sha_is_not_pinned():
    assert is_pinned(FULL_SHA[:7]) is False


def test_39_characters_is_not_pinned():
    assert is_pinned(FULL_SHA[:39]) is False


def test_empty_ref_is_not_pinned():
    assert is_pinned("") is False


# --- parse_uses ---

def test_parse_drops_the_comment():
    line = f"        uses: aquasecurity/trivy-action@{FULL_SHA} # v0.36.0"
    assert parse_uses(line) == ("aquasecurity/trivy-action", FULL_SHA)


def test_parse_skips_local_actions():
    assert parse_uses("      - uses: ./my-action") is None


def test_parse_skips_lines_that_are_not_uses():
    assert parse_uses("        run: terraform plan") is None


# --- find_unpinned, on a temporary workflow folder ---

def test_find_unpinned_reports_only_the_tag(tmp_path):
    workflows = tmp_path / ".github" / "workflows"
    workflows.mkdir(parents=True)
    (workflows / "ci.yml").write_text(
        "steps:\n"
        "  - uses: actions/checkout@v4\n"
        f"  - uses: aquasecurity/trivy-action@{FULL_SHA}\n"
    )

    problems = find_unpinned(workflows)

    assert len(problems) == 1
    _, line_no, action, ref = problems[0]
    assert (line_no, action, ref) == (2, "actions/checkout", "v4")
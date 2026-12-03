#!/usr/bin/env python3
"""fail if any in GitHub Action in .github/workflows isnt pinned to a full commit SHA."""

import re
import sys
from pathlib import Path

SHA_REGEX  = re.compile(r"[0-9a-f]{40}")

def is_pinned(ref: str) -> bool:
    """Return True if ref is a full commit SHA"""
    return SHA_REGEX.fullmatch(ref) is not None


USES_REGEX = re.compile(r"^\s*-?\s*uses:\s*['\"]?([^\s'\"#]+)")

def parse_uses(line: str):
    """Return (action, ref) for a 'uses:' line, or None if it's not one we check."""
    match = USES_REGEX.match(line)
    if not  match:
        return None

    value = match.group(1)
    if value.startswith("./"):
        return None

    if value.startswith("docker://"):
        return None
    
    action, _, ref = value.partition("@")
    return action, ref


def find_unpinned(workflows_dir: Path):
    """Return (file, line number, action, ref) for every action not pinned to a SHA."""
    problems = []
    files = sorted(workflows_dir.glob("*.yml")) + sorted(workflows_dir.glob("*.yaml"))

    for path in files:
        for line_no, line in enumerate(path.read_text().splitlines(), start=1):
            parsed = parse_uses(line)
            if parsed is None:
                continue
            action, ref = parsed
            if not is_pinned(ref):
                problems.append((path, line_no, action, ref))

    return problems


def main() -> int:
    workflows_dir = Path(".github/workflows")
    if not workflows_dir.is_dir():
        print(f"ERROR: {workflows_dir} not found. Run this from the repo root.")
        return 2

    problems = find_unpinned(workflows_dir)

    if not problems:
        print("OK: every action is pinned to a full commit SHA.")
        return 0

    print(f"FAIL: {len(problems)} action(s) not pinned to a full commit SHA:")
    for path, line_no, action, ref in problems:
        print(f"  {path}:{line_no}  {action}@{ref or '(no ref)'}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
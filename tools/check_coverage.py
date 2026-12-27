#!/usr/bin/env python3
"""Fail CI when hand-written lib coverage drops below the agreed floor.

Generated localizations and json_serializable outputs are excluded so the
number reflects code that developers actually maintain.
"""

from __future__ import annotations

import os
import pathlib
import sys


DEFAULT_MIN = 43.5


def main() -> int:
    path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "coverage/lcov.info")
    if not path.is_file():
        print(f"coverage file not found: {path}", file=sys.stderr)
        return 1

    minimum = float(os.environ.get("COVERAGE_MIN", DEFAULT_MIN))
    covered = 0
    total = 0
    selected = False
    for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        if line.startswith("SF:"):
            source = line[3:]
            selected = (
                source.startswith("lib/")
                and "/l10n/" not in source
                and not source.endswith(".g.dart")
            )
        elif selected and line.startswith("DA:"):
            total += 1
            hits = int(line.split(",", 2)[1])
            if hits > 0:
                covered += 1

    if total == 0:
        print("no instrumented lib lines found", file=sys.stderr)
        return 1

    percent = covered / total * 100
    print(
        f"lib coverage (excluding l10n/.g.dart): "
        f"{covered}/{total} = {percent:.2f}% (minimum {minimum:.1f}%)"
    )
    if percent + 1e-9 < minimum:
        print(
            "coverage is below the required floor; add tests or update the "
            "floor deliberately with a review.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

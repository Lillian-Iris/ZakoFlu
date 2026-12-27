#!/usr/bin/env python3
"""Fail CI when a lower layer imports a higher one.

Rules enforced here:
- widgets must not import screens;
- services and utils must not import providers;
- providers, services and utils must not import screens or widgets;
- models must not import any of the layers above.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path("lib/src")
RULES = {
    "widgets": ("screens",),
    "services": ("providers", "screens", "widgets"),
    "utils": ("providers", "screens", "widgets"),
    "providers": ("screens", "widgets"),
    "models": ("providers", "services", "screens", "widgets"),
}
IMPORT_RE = re.compile(r"""^import\s+['"]([^'"]+)['"]""", re.M)


def main() -> int:
    violations: list[str] = []
    for layer, forbidden in RULES.items():
        layer_dir = ROOT / layer
        for path in sorted(layer_dir.rglob("*.dart")):
            text = path.read_text(encoding="utf-8", errors="ignore")
            for target in IMPORT_RE.findall(text):
                normalized = target.replace("\\", "/")
                parts = pathlib.PurePosixPath(normalized).parts
                if any(bad in parts for bad in forbidden):
                    violations.append(f"{path}: imports {target}")

    if violations:
        print("layering violations:", file=sys.stderr)
        for violation in violations:
            print(f"  {violation}", file=sys.stderr)
        return 1
    print(f"layering check passed ({len(RULES)} layers)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

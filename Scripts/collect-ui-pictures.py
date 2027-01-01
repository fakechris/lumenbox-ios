#!/usr/bin/env python3
"""Copies the pictures `xcresulttool export attachments` wrote, each under the name its test gave it.

  Scripts/collect-ui-pictures.py <exported-attachments> <destination>
"""

from __future__ import annotations

import json
import pathlib
import re
import shutil
import sys


def main() -> int:
    source, destination = map(pathlib.Path, sys.argv[1:3])
    destination.mkdir(parents=True, exist_ok=True)
    copied = 0
    for test in json.loads((source / "manifest.json").read_text()):
        for attachment in test.get("attachments", []):
            file = source / attachment["exportedFileName"]
            if file.suffix.lower() not in {".png", ".jpg", ".jpeg", ".heic"}:
                continue
            # Xcode adds "_<index>_<uuid>" to the name the test gave.
            given = attachment.get("suggestedHumanReadableName") or file.name
            name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}$", "", pathlib.Path(given).stem)
            shutil.copyfile(file, destination / f"{re.sub(r'[^A-Za-z0-9._-]+', '-', name)}{file.suffix}")
            copied += 1
    print(f"{copied} pictures in {destination}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

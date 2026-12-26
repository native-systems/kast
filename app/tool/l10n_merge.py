#!/usr/bin/env python3
"""Joins lib/l10n/parts/*.arb into lib/l10n/app_en.arb. Run from app/."""
import glob, json, sys

out = {"@@locale": "en"}
for path in sorted(glob.glob("lib/l10n/parts/*.arb")):
    try:
        part = json.load(open(path, encoding="utf-8"))
    except ValueError as e:
        sys.exit(f"{path}: not valid JSON: {e}")
    for key, value in part.items():
        if key == "@@locale":
            continue
        if key in out and out[key] != value:
            sys.exit(f"{path}: {key} is already defined with another value")
        out[key] = value
json.dump(out, open("lib/l10n/app_en.arb", "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print(len([k for k in out if not k.startswith("@")]), "texts")

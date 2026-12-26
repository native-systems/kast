#!/usr/bin/env python3
"""Checks lib/l10n/app_<lang>.arb against app_en.arb. Run from app/: tool/l10n_check.py fr"""
import json, re, sys

lang = sys.argv[1]
en = json.load(open("lib/l10n/app_en.arb", encoding="utf-8"))
try:
    tr = json.load(open(f"lib/l10n/app_{lang}.arb", encoding="utf-8"))
except ValueError as e:
    sys.exit(f"not valid JSON: {e}")
bad = []
if tr.get("@@locale") != lang:
    bad.append(f'"@@locale" must be "{lang}"')
keys = [k for k in en if not k.startswith("@")]
for k in keys:
    if k not in tr:
        bad.append(f"{k}: missing")
        continue
    if not isinstance(tr[k], str) or not tr[k].strip() and en[k].strip():
        bad.append(f"{k}: empty")
        continue
    names = lambda s: set(re.findall(r"\{(\w+)[,}]", s))
    if names(en[k]) != names(tr[k]):
        bad.append(f"{k}: placeholders {sorted(names(tr[k]))} but English has {sorted(names(en[k]))}")
    if "plural," in en[k] and "other{" not in tr[k].replace(" ", ""):
        bad.append(f"{k}: plural without an 'other' form")
    if tr[k].count("{") != tr[k].count("}"):
        bad.append(f"{k}: unbalanced braces")
    if "Tor" in en[k] and "Tor" not in tr[k]:
        bad.append(f"{k}: must keep the word Tor in Latin letters")
    if en[k].startswith(" ") != tr[k].startswith(" ") or en[k].endswith(" ") != tr[k].endswith(" "):
        bad.append(f"{k}: leading or trailing space differs from English")
for k in tr:
    if not k.startswith("@") and k not in en:
        bad.append(f"{k}: not in English")
print("\n".join(bad[:60]) or f"{lang}: {len(keys)} texts, all fine")
sys.exit(1 if bad else 0)

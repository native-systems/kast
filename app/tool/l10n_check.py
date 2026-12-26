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
    # The names English has; a one-word plural form in braces is not one
    names = set(re.findall(r"\{([A-Za-z]\w*)[,}]", en[k]))
    lost = [n for n in names if not re.search(r"\{" + n + r"[,}]", tr[k])]
    if lost:
        bad.append(f"{k}: placeholders {sorted(lost)} are missing")
    extra = set(re.findall(r"\{([A-Za-z]\w*)[,}]", tr[k])) - names
    if extra:
        bad.append(f"{k}: placeholders {sorted(extra)} are not in English")
    if "plural," in en[k] and "other{" not in tr[k].replace(" ", ""):
        bad.append(f"{k}: plural without an 'other' form")
    if tr[k].count("{") != tr[k].count("}"):
        bad.append(f"{k}: unbalanced braces")
    if "Tor" in en[k] and "Tor" not in tr[k]:
        bad.append(f"{k}: must keep the word Tor in Latin letters")
    # After a full-width colon no space is written
    wide = tr[k].endswith("：")
    if en[k].startswith(" ") != tr[k].startswith(" ") or (en[k].endswith(" ") != tr[k].endswith(" ") and not wide):
        bad.append(f"{k}: leading or trailing space differs from English")
for k in tr:
    if not k.startswith("@") and k not in en:
        bad.append(f"{k}: not in English")
print("\n".join(bad[:60]) or f"{lang}: {len(keys)} texts, all fine")
sys.exit(1 if bad else 0)

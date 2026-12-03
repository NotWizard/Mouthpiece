#!/usr/bin/env python3
"""Shared CI/release XCTest execution gate (the live AX suite is opt-in)."""
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    summary = json.load(source)
floor = int(sys.argv[2]) if len(sys.argv) > 2 else 390
total = int(summary.get("totalTestCount", 0))
passed = int(summary.get("passedTests", 0))
failed = int(summary.get("failedTests", 0))
skipped = int(summary.get("skippedTests", 0))
expected = int(summary.get("expectedFailures", 0))
print(f"total={total} passed={passed} failed={failed} skipped={skipped} expected={expected} floor={floor}")
if failed or skipped or expected or passed < floor or passed != total:
    sys.exit("XCTest gate failed: all required tests must execute and pass without skips or expected failures.")

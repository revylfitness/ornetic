#!/usr/bin/env python3
"""Exercise the offline verifier with fictional observations. Never opens a keychain or a service."""
from copy import deepcopy
from login_rehearsal import STEPS, verify_receipt


def check():
    pin = {"build": "a"*64, "manifest": "b"*64, "team": "TEST123456"}
    rows = []
    for i, step in enumerate(STEPS):
        row = dict(pin, step=step, at=f"2026-01-01T00:0{i}:00+00:00", uid=502, port=18417,
                   console=("one", "two", "two", "three", "three", "three")[i],
                   listening=i < 3, state="Running" if i < 3 else "Stopped")
        if step == "locked":
            row.update(state="locked", loginKeychainUnlocked=False)
        else:
            row.update(store="c"*64, atLogin=i < 2)
            if i < 3:
                row["generation"] = "first" if i == 0 else "second"
            if step == "unlocked":
                row["loginKeychainUnlocked"] = True
        rows.append(row)
    verify_receipt(rows, pin)
    for index, field, change in (
        (1, "console", "one"), (1, "generation", "first"), (2, "generation", "third"),
        (3, "listening", True), (4, "loginKeychainUnlocked", True), (4, "loginKeychainUnlocked", None),
        (5, "loginKeychainUnlocked", False), (5, "store", "d"*64), (5, "build", "e"*64),
    ):
        bad = deepcopy(rows)
        if change is None:
            del bad[index][field]
        else:
            bad[index][field] = change
        try:
            verify_receipt(bad, pin)
        except ValueError:
            continue
        raise AssertionError(f"Accepted a mismatched {field} for {STEPS[index]}")
    print("PASS offline receipt validation rejects contradictory keychain state, session, worker, store and build observations (fictional records only).")


if __name__ == "__main__":
    check()

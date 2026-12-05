#!/usr/bin/env python3
"""Have the pinned incumbent read a real Swift export of an entirely fictional account."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
core = Path(sys.argv[1]).resolve()
pin = "0aaf6d1c3a9eb28979145d13c831637254319c92"
if subprocess.check_output(["git", "-C", core, "rev-parse", "HEAD"], text=True).strip() != pin:
    raise SystemExit("Expected the 8.1.6 core source.")
if subprocess.check_output(["git", "-C", core, "status", "--porcelain", "--", "internal/auth/codex", "go.mod", "go.sum"]):
    raise SystemExit("Use an unmodified pinned core reader.")
with tempfile.TemporaryDirectory(prefix="ornetic-v8-reader-") as scratch:
    folder = Path(scratch).resolve()
    subprocess.run(["swift", "test", "-j", "8", "--filter", "testRestoreExportsConfirmedRotation"],
                   cwd=root, env=dict(os.environ, ORNETIC_V8_READER_FIXTURE=str(folder)), check=True)
    overlay = folder / "overlay.json"
    overlay.write_text(json.dumps({"Replace": {str(core / "internal/auth/codex/ornetic_recovery_test.go"):
                                               str(root / "scripts/gateway/v8-receipt_test.go")}}))
    runner = folder / "reader"
    subprocess.run(["go", "test", "-mod=readonly", "-overlay", overlay, "-c", "-o", runner, "./internal/auth/codex"],
                   cwd=core, check=True)
    subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", runner,
                    "-test.run=^TestOrneticRestoredReceipt$", "-test.v"], cwd=folder, check=True,
                   env={"PATH": "/usr/bin:/bin", "HOME": scratch, "TMPDIR": scratch,
                        "ORNETIC_SYNTHETIC_AUTH": str(folder / "synthetic")})
print("PASS pinned 8.1.6 reads Swift-restored credential and receipt; incomplete claim refuses without a network call")

#!/usr/bin/env python3
"""Caller loss, worker loss and timeout on the packaged supervisor. Only our temporary child tree is signalled."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def owner(root, helper, seconds):
    fd = os.open(root / "lock", os.O_CREAT | os.O_RDWR, 0o600)
    if fd != 3:
        os.dup2(fd, 3)
        os.close(fd)
    fcntl.flock(3, fcntl.LOCK_EX)
    environment = {"HOME": str(root), "TMPDIR": str(root), "PATH": "/bin:/usr/bin"}
    profile = ('(version 1)(allow default)(deny network* file-write*)'
               '(deny file-read* (subpath "/Users"))(allow file-write* (subpath ' + json.dumps(str(root)) + '))')
    command = 'echo $$ > process; /bin/sleep 30 & p=$!; echo "$p" > descendant; wait "$p"'
    child = subprocess.Popen([helper, seconds, "/usr/bin/sandbox-exec", "-p", profile, "/bin/sh", "-c", command],
                             cwd=root, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True, pass_fds=(3,))
    (root / "worker").write_text(str(child.pid))
    os.close(3)
    child.wait()


def unlocked(path):
    with path.open("r+") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        return True


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def until(condition, seconds=8):
    end = time.monotonic() + seconds
    while not condition():
        if time.monotonic() >= end:
            raise AssertionError("fixture did not settle within its deadline")
        time.sleep(0.025)


def test(base, mode, helper):
    root = base / mode
    root.mkdir()
    process = subprocess.Popen([sys.executable, __file__, "owner", str(root), str(helper), "2" if mode=="timeout" else "15"])
    try:
        until(lambda: (root / "descendant").exists() and (root / "worker").exists())
        worker, target, descendant = [int((root / p).read_text()) for p in ("worker", "process", "descendant")]
        assert os.getpgid(target) == os.getpgid(descendant) == worker
        assert not unlocked(root / "lock")
        if mode == "caller":
            process.kill()
        if mode == "worker":
            os.kill(worker, signal.SIGKILL)
        process.wait(timeout=6)
        until(lambda: not alive(target) and not alive(descendant) and unlocked(root / "lock"))
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    print(mode + ": owned descendants exited and the legacy lock became available.", flush=True)


if __name__ == "__main__":
    if len(sys.argv)>1 and sys.argv[1]=="owner":
        owner(Path(sys.argv[2]), sys.argv[3], sys.argv[4])
    else:
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ornetic-guardian-") as tmp:
            base=Path(tmp)
            helper=base/"OrneticPluginSupervisor"
            shutil.copy2(Path(sys.argv[1]).resolve(strict=True),helper)
            subprocess.run(["/usr/bin/codesign","--force","--sign","-","--options","runtime","--timestamp=none",helper],check=True,capture_output=True)
            subprocess.run(["/usr/bin/codesign","--verify","--strict",helper],check=True,capture_output=True)
            for mode in ("caller","worker","timeout"):
                test(base,mode,helper)

#!/usr/bin/env python3
"""Observe real login/Keychain transitions in an EMPTY disposable Mac login. Never changes them."""
import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile

STEPS = ("running", "signed-in", "policy-off", "signed-in-off", "locked", "unlocked")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def compare(step, rows, r):
    require(len(rows) < len(STEPS) and STEPS[len(rows)] == step, "Capture the phases in order.")
    if rows:
        require(all(rows[0][k] == r[k] for k in ("build", "uid", "port")), "Build, user or port changed.")
    if step in ("signed-in", "signed-in-off"):
        require(r["console"] != rows[-1]["console"], "A new macOS console login has not been observed.")
    elif rows:
        require(r["console"] == rows[-1]["console"], "This step must use the same console login.")
    if step == "locked":
        require(r["state"] == "locked" and not r["listening"], "The signed supervisor did not report a locked vault on the stopped service.")
        return
    want_running = step in ("running", "signed-in", "policy-off")
    require(r["state"] == ("Running" if want_running else "Stopped") and r["listening"] == want_running,
            "The signed control status and the socket observed before contacting it must agree.")
    require(r["atLogin"] == (step in ("running", "signed-in")), "The saved start-at-login policy does not match this step.")
    if want_running:
        require(bool(r.get("generation")), "A worker generation is missing.")
    if step == "signed-in":
        require(r["generation"] != rows[-1]["generation"], "The earlier worker generation is still present.")
    if step == "policy-off":
        require(r["generation"] == rows[-1]["generation"], "Changing the login preference interrupted the running worker.")


def console_epoch(uid):
    raw = subprocess.check_output(["/usr/sbin/scutil"], input="show State:/Users/ConsoleUser\n", text=True)
    sessions = []
    for row in re.findall(r"(?ms)^\s*\d+ : <dictionary> \{(.*?)^\s*\}", raw):
        fields = dict(re.findall(r"(?m)^\s*(\w+) : (\S+)\s*$", row))
        if (fields.get("kCGSSessionOnConsoleKey") == "TRUE" and fields.get("kCGSessionLoginDoneKey") == "TRUE"
                and fields.get("kCGSSessionUserIDKey") == str(uid) and fields.get("kCGSSessionAuditIDKey","").isdigit()):
            sessions.append(fields["kCGSSessionAuditIDKey"])
    require(len(sessions) == 1, "Run this from the disposable user's active macOS console.")
    boot = subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], text=True).strip()
    return boot+":"+sessions[0]


def listening(port, worker):
    scan = subprocess.run(["/usr/sbin/lsof","-nP","-w","-a","-iTCP:"+str(port),"-sTCP:LISTEN","-Fpn"],
                          capture_output=True, text=True)
    if scan.returncode == 1 and not scan.stdout and not scan.stderr:
        return False
    pids=re.findall(r"(?m)^p(\d+)$",scan.stdout)
    require(scan.returncode==0 and len(pids)==1 and scan.stdout.splitlines().count("n127.0.0.1:"+str(port))==1,
            "Cannot identify one loopback listener on the selected port.")
    proc = ctypes.CDLL("/usr/lib/libproc.dylib"); buf=ctypes.create_string_buffer(4096)
    require(proc.proc_pidpath(int(pids[0]),buf,len(buf))>0 and Path(os.fsdecode(buf.value)).resolve()==worker,
            "Another process owns this port.")
    return True


def capture(step, port, app):
    uid=os.geteuid(); home=Path.home().resolve()
    require(uid!=0 and os.stat("/dev/console").st_uid==uid and 1024<=port<=65535 and port!=8317, "Use a disposable console user and a spare port.")
    for path in ("Library/Application Support/com.cpa.gui", ".t3/userdata", ".claude", ".codex"):
        require(not (home/path).exists(), "This login contains Easy, T3 or CLI data. Use an empty disposable login.")
    require(app in (home/"Applications/Ornetic.app",Path("/Applications/Ornetic.app")), "Use the installed signed Ornetic bundle.")
    subprocess.run(["/usr/bin/codesign","--verify","--deep","--strict",app],check=True)
    label="dev.local.profiledeck.gateway"; service="gui/"+str(uid)+"/"+label
    subprocess.run(["/bin/launchctl","print",service],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    require(subprocess.run(["/usr/bin/pgrep","-U",str(uid),"-x","ProfileDeck"],stdout=subprocess.DEVNULL).returncode==1,
            "Quit the Ornetic window and app before observing its independent service.")
    binary=app/"Contents/MacOS/ProfileDeck"; worker=(app/"Contents/Library/Helpers/OrneticGateway").resolve()
    obs={"step":step,"at":datetime.datetime.now(datetime.timezone.utc).isoformat(),"uid":uid,"port":port,
         "build":hashlib.sha256(binary.read_bytes()).hexdigest(),"console":console_epoch(uid),"listening":listening(port,worker)}
    # Inspect the socket BEFORE the XPC request: a status query that woke launchd cannot prove automatic startup.
    response=subprocess.run([binary,"pdctl","gateway","status","--json"],capture_output=True,text=True,timeout=12)
    s=json.loads(response.stdout)
    if step=="locked":
        require(response.returncode!=0 and s=={"state":"locked"}, "Unlocking was not the reason for the refusal.")
    else:
        require(response.returncode==0 and s["configured"] and s["port"]==port and s["accounts"]==s["modelKeys"]==0,
                "Use a configured, empty test gateway on the selected port.")
        require((s.get("runningPort")==port) == obs["listening"], "Status and the physical listener disagree.")
    obs.update({k:s[k] for k in ("state","atLogin","generation") if k in s})
    return obs


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("step",choices=STEPS);ap.add_argument("--port",type=int,required=True)
    ap.add_argument("--app",type=Path,default=Path.home()/"Applications/Ornetic.app")
    args=ap.parse_args()
    obs=capture(args.step,args.port,args.app.resolve())
    folder=Path.home()/"Library/Application Support/Ornetic Session Rehearsal"
    folder.mkdir(mode=0o700,exist_ok=True)
    st=folder.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid==os.geteuid() and st.st_mode&0o077==0,"The receipt directory must be private.")
    import fcntl
    fd=os.open(folder,os.O_RDONLY|os.O_NOFOLLOW)
    try:
        fcntl.flock(fd,fcntl.LOCK_EX)
        target=folder/"login-evidence.json";require(not target.is_symlink(),"Unexpected receipt file.")
        rows=json.loads(target.read_bytes()) if target.exists() else []
        compare(args.step,rows,obs);rows.append(obs)
        with tempfile.NamedTemporaryFile(mode="w",dir=folder,delete=False) as tmp:
            json.dump(rows,tmp,indent=2);tmp.write("\n");tmp.flush();os.fsync(tmp.fileno())
        os.replace(tmp.name,target);os.fsync(fd)
    finally:os.close(fd)
    print("Recorded "+args.step+" in "+str(target))


if __name__=="__main__":
    try: main()
    except (OSError,ValueError,subprocess.SubprocessError,KeyError) as err: raise SystemExit(str(err))

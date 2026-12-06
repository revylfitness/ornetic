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
from install_bundle import verify_new

STEPS = ("running", "signed-in", "policy-off", "signed-in-off", "locked", "unlocked")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def compare(step, rows, r):
    require(len(rows) < len(STEPS) and STEPS[len(rows)] == step, "Capture the phases in order.")
    if rows:
        require(all(rows[0].get(k) == r[k] for k in ("build", "manifest", "team", "uid", "port")), "Signed build, user or port changed.")
    if step in ("signed-in", "signed-in-off"):
        require(r["console"] != rows[-1]["console"], "A new macOS console login has not been observed.")
    elif rows:
        require(r["console"] == rows[-1]["console"], "This step must use the same console login.")
    if step in ("locked", "unlocked"):
        require(r.get("loginKeychainUnlocked") is (step == "unlocked"),
                "The login keychain lock state was not independently confirmed.")
    if step == "locked":
        require(r["state"] == "locked" and not r["listening"], "The signed supervisor did not report a locked vault on the stopped service.")
        return
    require(bool(re.fullmatch("[0-9a-f]{64}",r.get("store",""))) and (not rows or r["store"]==rows[0]["store"]),
            "The original protected configuration was not recovered.")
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


def login_keychain_unlocked(home):
    # Inspect only the lock bit on this disposable user's login keychain. No item queries or UI.
    path = home/"Library/Keychains/login.keychain-db"
    require(path.is_file() and not path.is_symlink(), "The disposable user's login keychain is unavailable.")
    security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    ref, flags = ctypes.c_void_p(), ctypes.c_uint32()
    security.SecKeychainOpen.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]
    security.SecKeychainOpen.restype = ctypes.c_int32
    security.SecKeychainGetStatus.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
    security.SecKeychainGetStatus.restype = ctypes.c_int32
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None
    require(security.SecKeychainOpen(os.fsencode(path), ctypes.byref(ref)) == 0 and ref.value,
            "macOS could not open a reference to the disposable login keychain.")
    try:
        require(security.SecKeychainGetStatus(ref, ctypes.byref(flags)) == 0,
                "macOS did not report a login keychain lock state.")
        return bool(flags.value & 1)  # kSecUnlockStateStatus
    finally:
        cf.CFRelease(ref)


def signed_candidate(app):
    team=verify_new(app); manifest=(app/"Contents/Resources/GatewayBuild.json").read_bytes()
    hashes=json.loads(manifest)["helpers"]
    names={"OrneticGateway","OrneticGatewaySupervisor","OrneticGatewayRehearsal","OrneticPluginSupervisor"}
    require(set(hashes)==names,"Unexpected signed helper manifest.")
    for name in names:
        require(hashlib.sha256((app/"Contents/Library/Helpers"/name).read_bytes()).hexdigest()==hashes[name],"Installed helper differs from the signed manifest.")
    return {"team":team,"manifest":hashlib.sha256(manifest).hexdigest(),
            "build":hashlib.sha256((app/"Contents/MacOS/ProfileDeck").read_bytes()).hexdigest()}


def capture(step, port, app, candidate=None):
    uid=os.geteuid(); home=Path.home().resolve()
    require(uid!=0 and os.stat("/dev/console").st_uid==uid and 1024<=port<=65535 and port!=8317, "Use a disposable console user and a spare port.")
    for path in ("Library/Application Support/com.cpa.gui", ".t3/userdata", ".claude", ".codex"):
        require(not (home/path).exists(), "This login contains Easy, T3 or CLI data. Use an empty disposable login.")
    require(app in (home/"Applications/Ornetic.app",Path("/Applications/Ornetic.app")), "Use the installed signed Ornetic bundle.")
    signed=signed_candidate(app)
    if candidate:
        expected=json.loads(candidate.read_bytes())
        require(expected==signed,"This installed app is not the signed candidate in the kit.")
    label="dev.local.profiledeck.gateway"; service="gui/"+str(uid)+"/"+label
    subprocess.run(["/bin/launchctl","print",service],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    require(subprocess.run(["/usr/bin/pgrep","-U",str(uid),"-x","ProfileDeck"],stdout=subprocess.DEVNULL).returncode==1,
            "Quit the Ornetic window and app before observing its independent service.")
    binary=app/"Contents/MacOS/ProfileDeck"; worker=(app/"Contents/Library/Helpers/OrneticGateway").resolve()
    obs={"step":step,"at":datetime.datetime.now(datetime.timezone.utc).isoformat(),"uid":uid,"port":port,
         **signed,"console":console_epoch(uid),"listening":listening(port,worker)}
    if step in ("locked", "unlocked"):
        obs["loginKeychainUnlocked"] = login_keychain_unlocked(home)
        require(obs["loginKeychainUnlocked"] == (step == "unlocked"),
                "Set the disposable login keychain to the requested state before recording this phase.")
    # Inspect the socket BEFORE the XPC request: a status query that woke launchd cannot prove automatic startup.
    response=subprocess.run([binary,"pdctl","gateway","status","--json"],capture_output=True,text=True,timeout=12)
    s=json.loads(response.stdout)
    if "loginKeychainUnlocked" in obs:
        require(login_keychain_unlocked(home) == obs["loginKeychainUnlocked"],
                "The login keychain changed state during the observation.")
    if step=="locked":
        require(response.returncode!=0 and s=={"state":"locked"}, "Unlocking was not the reason for the refusal.")
    else:
        require(response.returncode==0 and s["configured"] and s["port"]==port and s["accounts"]==s["modelKeys"]==0,
                "Use a configured, empty test gateway on the selected port.")
        require((s.get("runningPort")==port) == obs["listening"], "Status and the physical listener disagree.")
        require(isinstance(s.get("instance"),str) and s["instance"],"The gateway did not identify its protected configuration.")
        obs["store"]=hashlib.sha256(s["instance"].encode()).hexdigest()
    obs.update({k:s[k] for k in ("state","atLogin","generation") if k in s})
    return obs


def verify_receipt(rows,expected):
    require(isinstance(rows,list) and len(rows)==len(STEPS),"The six console observations are incomplete.")
    prior=None
    for i,(step,r) in enumerate(zip(STEPS,rows)):
        require(isinstance(r,dict) and r.get("step")==step and all(r.get(k)==expected[k] for k in ("team","manifest","build")),
                "A phase or signed candidate does not match.")
        require(isinstance(r.get("uid"),int) and r["uid"]>0 and 1024<=r["port"]<=65535 and r["port"]!=8317 and bool(r.get("console")),
                "Missing disposable user, console or port.")
        at=datetime.datetime.fromisoformat(r["at"])
        require(at.tzinfo is not None and (prior is None or at>=prior),"Observation timestamps are out of order.")
        prior=at;compare(step,rows[:i],r)
    require(len({r["console"] for r in rows})==3,"Expected three distinct console sessions.")


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("step",choices=STEPS,nargs="?");ap.add_argument("--port",type=int)
    ap.add_argument("--verify-receipt",type=Path,help="Check a finished evidence file against the kit, without contacting any service")
    ap.add_argument("--app",type=Path,default=Path.home()/"Applications/Ornetic.app")
    local=Path(__file__).resolve().with_name("candidate.json")
    ap.add_argument("--candidate",type=Path,default=local if local.is_file() else None,help="Expected signed build (automatic in a kit)")
    args=ap.parse_args()
    if args.verify_receipt:
        require(args.step is None and args.port is None and args.candidate,"Use a kit candidate and one completed receipt.")
        verify_receipt(json.loads(args.verify_receipt.read_bytes()),json.loads(args.candidate.read_bytes()))
        print("Verified six recorded observations for the expected signed candidate.");return
    require(args.step is not None and args.port is not None,"Supply a phase and its spare port.")
    obs=capture(args.step,args.port,args.app.resolve(),args.candidate)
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

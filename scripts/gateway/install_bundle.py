"""Stage and verify an Ornetic bundle before an atomic same-volume exchange. Keep the previous binary and sealed data."""
import argparse, contextlib, ctypes, fcntl, json, os, pathlib, plistlib, shutil, sqlite3, subprocess, tempfile
ID="dev.local.profiledeck"
def run(args,**kwargs):return subprocess.run(args,check=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,**kwargs)
def signature(app):
    run(["/usr/bin/codesign","--verify","--deep","--strict",str(app)])
    raw=subprocess.run(["/usr/bin/codesign","-dv",str(app)],capture_output=True,check=True).stderr.decode()
    fields=dict(line.split("=",1) for line in raw.splitlines() if "=" in line)
    if not fields.get("TeamIdentifier") or fields["TeamIdentifier"]=="not set":raise ValueError("Unsigned bundle")
    return fields["Identifier"],fields["TeamIdentifier"]
def swap(a,b):
    libc=ctypes.CDLL("/usr/lib/libSystem.B.dylib",use_errno=True)
    if libc.renamex_np(os.fsencode(a),os.fsencode(b),2)!=0:raise OSError(ctypes.get_errno(),"atomic bundle swap failed")
    fd=os.open(a.parent,os.O_RDONLY);os.fsync(fd);os.close(fd)
def verify_new(app):
    ident,team=signature(app)
    if ident!=ID:raise ValueError("Wrong Ornetic bundle")
    agents=app/"Contents/Library/LaunchAgents";helpers=app/"Contents/Library/Helpers"
    plist=plistlib.loads((agents/"dev.local.profiledeck.gateway.plist").read_bytes())
    if plist.get("BundleProgram")!="Contents/Library/Helpers/OrneticGatewaySupervisor":raise ValueError("Wrong agent program")
    for binary,suffix in [("OrneticGateway","worker"),("OrneticGatewaySupervisor","supervisor"),("OrneticGatewayRehearsal","rehearsal")]:
        if signature(helpers/binary)!=(ID+".gateway."+suffix,team):raise ValueError("Helper identity mismatch")
    return team
def install(src,dst,vault,archive,fixture=False,fail_check=False):
    team=verify_new(src)
    if dst.is_symlink() or (dst.exists() and signature(dst)!=(ID,team)):raise ValueError("Unrecognized destination")
    if vault.is_symlink() or archive.is_symlink():raise ValueError("Unrecognized recovery directory")
    if vault.exists() and (os.stat(vault).st_uid!=os.getuid() or os.stat(vault).st_mode&0o077):raise ValueError("Unexpected vault permissions")
    dst.parent.mkdir(parents=True,exist_ok=True)
    with contextlib.ExitStack() as locks:
        if vault.is_dir():
            for name in ["rescue.lock","handoff.lock","worker.lock","state.lock","activity.lock"]:
                fd=os.open(vault/name,os.O_CREAT|os.O_NOFOLLOW|os.O_RDWR,0o600);locks.callback(os.close,fd)
                try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
                except BlockingIOError:raise ValueError("The gateway is busy. Leave the current bundle running.")
            if (vault/"handoff.sealed").exists():raise ValueError("Retain the runtime associated with the existing handoff; automatic upgrade is unavailable.")
        archive.mkdir(parents=True,exist_ok=True,mode=0o700)
        saved=pathlib.Path(tempfile.mkdtemp(prefix="upgrade-",dir=archive))
        if vault.exists():
            sealed=saved/"sealed";sealed.mkdir(mode=0o700)
            for p in vault.glob("*.sealed"):
                if p.is_symlink() or not p.is_file():raise ValueError("Unexpected state file")
                shutil.copy2(p,sealed/p.name)
            history=vault/"activity.sqlite"
            if history.exists():
                if history.is_symlink():raise ValueError("Unexpected activity database")
                with contextlib.closing(sqlite3.connect(history.as_uri()+"?mode=ro",uri=True)) as db, contextlib.closing(sqlite3.connect(sealed/history.name)) as backup:
                    db.backup(backup);os.chmod(sealed/history.name,0o600)
                    if backup.execute("pragma quick_check").fetchone()!=("ok",):raise ValueError("Unreadable activity backup")
        with tempfile.TemporaryDirectory(prefix=".ornetic-install-",dir=dst.parent) as temporary:
            staged=pathlib.Path(temporary)/"Ornetic.app";run(["/usr/bin/ditto",str(src),str(staged)]);verify_new(staged)
            prior=dst.exists()
            if prior:swap(staged,dst)
            else:os.rename(staged,dst)
            try:
                verify_new(dst)
                run([dst/"Contents/MacOS/ProfileDeck","pdctl","status","--demo"],timeout=30)
                if fail_check:
                    if not fixture:raise ValueError("Fixture-only option")
                    raise ValueError("Fictional failure after swap")
                # copy & compatibility check above are read-only: no process has mutated sealed state.
                if vault.is_dir() and (vault/"state.sealed").exists():
                    if not fixture:run([dst/"Contents/Library/Helpers/OrneticGatewaySupervisor","--check-state"],timeout=15)
                    else:
                        for p in (saved/"sealed").iterdir():
                            if p.suffix==".sealed" and p.read_bytes()!=(vault/p.name).read_bytes():raise ValueError("State changed during upgrade")
                if prior:os.rename(staged,saved/"Ornetic.app")
            except BaseException:
                if prior:swap(staged,dst)
                elif dst.exists():os.rename(dst,staged)
                # No data migration ran; the protected snapshot is available for explicit repair.
                raise
        (saved/"manifest.json").write_text(json.dumps({"v":1,"installed":str(dst),"previous":prior,"team":team}))
        return saved
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("source",type=pathlib.Path);p.add_argument("destination",type=pathlib.Path);p.add_argument("vault",type=pathlib.Path);p.add_argument("archive",type=pathlib.Path)
    a=p.parse_args()
    try:print("Recovery copy:",install(a.source,a.destination,a.vault,a.archive))
    except (OSError,ValueError,subprocess.SubprocessError) as e:raise SystemExit("Installation did not pass verification: "+str(e))

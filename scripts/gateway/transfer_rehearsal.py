#!/usr/bin/env python3
"""Prove final-copy refusal with independent fixture processes and a real spare-port v8 incumbent."""
import argparse, contextlib, fcntl, hashlib, http.client, json, os, pathlib, shutil, signal, sqlite3, subprocess, sys, tempfile, time
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import PIN

KEY, MANAGEMENT = "fictional-transfer-client", "fictional-transfer-management"
LAB = ROOT / ".build/debug/GatewayLab"

def probe(port, path, key):
    assert 1023 < port < 65536 and port != 8317
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
    try:
        conn.request("GET", path, headers={"Authorization":"Bearer "+key})
        response = conn.getresponse()
        return response.status
    except (ConnectionError, OSError):
        return 0
    finally:
        conn.close()

def writer(folder, verb):
    # This process has its own descriptors and knows nothing about the Ornetic journal.
    assert folder.resolve().parent.name.startswith("ornetic-transfer-") and folder.name == "ornetic-candidate"
    source = folder / "easy"
    file = source / "accounts/fixture.json"
    if verb == "credential":
        raw = file.read_bytes()
        assert b"fixture-access-0" in raw
        file.write_bytes(raw.replace(b"fixture-access-0", b"fixture-access-1"))
    elif verb == "claim":
        key = hashlib.sha256(b"fixture-client-id\0fixture-refresh").hexdigest()
        (file.parent / ".codex-refresh" / key).mkdir(parents=True)
    elif verb == "try-credential":
        with open(str(file)+".lock","a+b") as lock:
            try:
                fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            raise AssertionError("credential writer obtained the incumbent's lock")
    else:
        with contextlib.closing(sqlite3.connect(source/"usage-records/usage.db",timeout=0)) as db:
            try:
                if verb == "inbox": db.execute("insert into usage_inbox values('pending')")
                else: db.execute("update model_prices set cost=9")
                db.commit()
            except sqlite3.OperationalError as e:
                if verb == "try-history" and "locked" in str(e): return
                raise
            assert verb != "try-history", "independent collector wrote under the database lease"

def wait_until(check,seconds=8):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        if check():return
        time.sleep(.03)
    raise AssertionError("transfer fixture did not reach its checkpoint")

def controller(vault):
    assert vault.resolve().parent.name.startswith("ornetic-transfer-") and vault.name=="ornetic-candidate"
    with open(vault/"driver.lock","a+b") as lease:
        fcntl.flock(lease,fcntl.LOCK_EX|fcntl.LOCK_NB);(vault/"driver-ready").touch()
        wait_until(lambda:(vault/"final-copy-allowed").exists())
        for verb in ("stage-only","copied","activate-import","testing"):
            subprocess.run([LAB,verb,vault],check=True)
        (vault/"driver-at-checkpoint").touch()
        signal.pause()

def crash_controller(vault,root,port,worker,ctl,write,sender):
    source=vault/"easy"; dbfile=source/"usage-records/usage.db"
    # These leases outlive the controller. A separate process tries each write.
    with open(str(source/"accounts/fixture.json")+".lock","a+b") as lock, contextlib.closing(sqlite3.connect(dbfile)) as db, contextlib.ExitStack() as jobs:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB);db.execute("begin immediate")
        # Capture the old receipt bytes, including the token that led to the current distributed grant.
        old=source/"accounts/.codex-refresh"/hashlib.sha256(b"fixture-client-id\0fixture-previous").hexdigest()/"receipt"
        before=old.read_bytes()
        def spawn(cmd,environment):
            proc=subprocess.Popen(cmd,env=environment,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            def stop():
                if proc.poll() is None:proc.terminate()
                try:proc.wait(3)
                except subprocess.TimeoutExpired:proc.kill();proc.wait()
            jobs.callback(stop);return proc
        driver=spawn([sys.executable,__file__,"--controller",vault],env(root))
        wait_until(lambda:(vault/"driver-ready").exists())
        guardian=spawn([*sandbox([port],root,LAB,allow_bind=True),LAB,"watch-reference",vault,str(port)],env(root))
        # Watchdog launches the reference on recovery, outliving the killed driver.
        def cleanup_core():
            pidfile=vault/"restored-pid"
            if not pidfile.exists():return
            pid=int(pidfile.read_text());assert pid>1
            image=subprocess.run(["/bin/ps","-p",str(pid),"-o","comm="],capture_output=True,text=True)
            if image.returncode==0 and pathlib.Path(image.stdout.strip()).resolve()==(root/"reference").resolve():os.kill(pid,signal.SIGTERM)
        jobs.callback(cleanup_core)
        wait_until(lambda:(vault/"watchdog-ready.json").exists())
        assert sender()==0
        write("try-credential");write("try-history")
        (vault/"final-copy-allowed").touch()
        wait_until(lambda:(vault/"driver-at-checkpoint").exists())
        candidate=spawn([*sandbox([],root,worker,allow_bind=True),worker,"--rehearsal",vault,"http://127.0.0.1:"+str(free_port()),str(port)],env(root))
        def bound():
            f=vault/"ready.json"
            if not f.exists():return False
            row=json.loads(f.read_bytes());return row["port"]==port and row["pid"]==candidate.pid
        wait_until(bound); driver.kill();assert driver.wait(3)==-signal.SIGKILL
        assert guardian.wait(15)==0 and candidate.wait(3)==0 and ctl("journal").strip()==b"restored"
        assert sender()==200 and answer(port,"/v8/management/server/server-id",MANAGEMENT)[1]["server-id"]=="36a81bfd-97fc-483e-802e-dfc615419893"
        expected=json.loads(ctl("verify-history"))
        assert expected["events"]==1 and expected["total"]==4 and expected["pendingInbox"]==expected["failedInbox"]==0
        assert old.read_bytes()==before and json.loads(before)["value"]["refresh_token"]==json.loads((source/"accounts/fixture.json").read_bytes())["refresh_token"]
        assert db.execute("select count(*),sum(total_tokens) from usage_events").fetchone()==(1,4)
        assert db.execute("select status from usage_inbox").fetchall()==[("processed",)]
        write("try-credential");write("try-history")

def exercise(root, binary, worker, case):
    vault=root/"ornetic-candidate"; vault.mkdir(mode=0o700)
    src=vault/"easy"; core=src/"cpa-core"; auth=src/"accounts"; history=src/"usage-records"
    for d in (core,auth,history): d.mkdir(parents=True)
    port=free_port(); sid="36a81bfd-97fc-483e-802e-dfc615419893"
    conf=core/"config.yaml"; conf.write_text(json.dumps({"config-version":8,"server":{"host":"127.0.0.1","port":port,"server-id":sid},
        "management":{"secret-key":MANAGEMENT,"disable-control-panel":True},"access":{"api-keys":[KEY]},"oauth":{"auth-dir":str(auth)}}))
    (auth/"fixture.json").write_text(json.dumps({"type":"codex","email":"fixture@example.invalid","account_id":"fictional-id",
        "access_token":"fixture-access-0","refresh_token":"fixture-refresh","client_id":"fixture-client-id","expired":"2099-01-01T00:00:00Z"}))
    dbfile=history/"usage.db"
    with contextlib.closing(sqlite3.connect(dbfile)) as db:
        db.executescript("""PRAGMA journal_mode=WAL;
            CREATE TABLE usage_events(failed,canceled,input_tokens,output_tokens,reasoning_tokens,cache_read_tokens,cache_creation_tokens,total_tokens);
            INSERT INTO usage_events VALUES(0,0,3,1,0,0,0,4);
            CREATE TABLE usage_inbox(status); CREATE TABLE model_prices(cost); INSERT INTO model_prices VALUES(1);""")
    if case=="controller-loss":
        old=auth/".codex-refresh"/hashlib.sha256(b"fixture-client-id\0fixture-previous").hexdigest();old.mkdir(parents=True)
        (old/"receipt").write_text(json.dumps({"value":{"access_token":"fixture-access-0","refresh_token":"fixture-refresh","expire":"2099-01-01T00:00:00Z"}}))
        with contextlib.closing(sqlite3.connect(dbfile)) as db:
            db.execute("insert into usage_inbox values('processed')");db.commit()
    def ctl(verb,ok=True):
        p=subprocess.run([LAB,verb,vault],capture_output=True,timeout=12)
        assert (p.returncode==0)==ok,(case,verb,p.returncode,p.stderr.decode())
        return p.stdout
    def write(verb):
        subprocess.run([sys.executable,__file__,"--writer",vault,verb],check=True,timeout=6)
    def sender(path="/v1/models"):
        return int(subprocess.check_output([sys.executable,__file__,"--sender",str(port),path],timeout=5))
    def incumbent():
        return service([*sandbox([],root,binary,allow_bind=True),binary,"-config",conf],core,
            lambda _:port if answer(port,"/v8/management/server/server-id",MANAGEMENT)[1].get("server-id")==sid else None,env(root))
    with incumbent():
        assert sender()==200
        files=answer(port,"/v0/management/auth-files",MANAGEMENT)[1]["files"]
        record,=files
        assert record["name"]=="fixture.json"
        bindings=vault/"bindings.json"; bindings.write_text(json.dumps([{"file":record["name"],"id":record["id"],"index":record["auth_index"],"models":["gpt-6.1-sol"]}])); bindings.chmod(0o600)
        ctl("stage-only"); ctl("arm-import"); ctl("mutation")
    assert sender()==0
    ctl("fenced")
    if case=="controller-loss":
        crash_controller(vault,root,port,worker,ctl,write,sender)
    elif case=="positive":
        with open(str(auth/"fixture.json")+".lock","a+b") as lock, contextlib.closing(sqlite3.connect(dbfile)) as db:
            fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
            db.execute("BEGIN IMMEDIATE")
            write("try-credential"); write("try-history")
            ctl("stage-only"); ctl("copied"); ctl("activate-import"); ctl("testing")
            def ready(proc):
                row=json.loads((vault/"ready.json").read_bytes())
                return port if row["port"]==port and row["pid"]==proc.pid else None
            fixture="http://127.0.0.1:"+str(free_port())
            with service([*sandbox([],root,worker,allow_bind=True),worker,"--rehearsal",vault,fixture,str(port)],root,ready,env(root)):
                assert sender()!=200
                assert ctl("journal").strip()==b"restoring"
            ctl("restore-import")
        # Restart only the private pinned subprocess; a fresh authenticated read must identify it.
        with incumbent():
            assert sender()==200 and answer(port,"/v8/management/server/server-id",MANAGEMENT)[1]["server-id"]==sid
        assert json.loads(ctl("verify-history"))["events"]==1
    elif case=="inbox":
        write(case); ctl("stage-only"); ctl("copied",False)
        assert ctl("journal").strip()==b"fenced"
    else:
        ctl("copied")
        if case=="after-activation": ctl("activate-import")
        # Same-size credential or price edit (identical counters); a new claim changes no listed credential.
        write("price" if case=="after-activation" else case)
        ctl("stage-only",False)
        ctl("testing" if case=="after-activation" else "activate-import",False)
        assert ctl("journal").strip()==b"copied" and sender()==0
        if case=="after-activation":
            ctl("restoring"); ctl("restore-import",False)
            with contextlib.closing(sqlite3.connect(dbfile)) as db:
                assert db.execute("select cost from model_prices").fetchone()==(9,)
    print("PASS final copy:",case,flush=True)

def run(reference,bindir,only=None):
    for case in ([only] if only else ("positive","price","credential","claim","inbox","after-activation","controller-loss")):
        with tempfile.TemporaryDirectory(prefix="ornetic-transfer-") as tmp:
            root=pathlib.Path(tmp).resolve(); binary=root/"reference"; shutil.copy2(reference,binary)
            assert hashlib.sha256(binary.read_bytes()).hexdigest()==PIN
            exercise(root,binary,bindir/"OrneticGateway",case)
if __name__=="__main__":
    if sys.argv[1]=="--writer": writer(pathlib.Path(sys.argv[2]),sys.argv[3])
    elif sys.argv[1]=="--controller": controller(pathlib.Path(sys.argv[2]))
    elif sys.argv[1]=="--sender": print(probe(int(sys.argv[2]),sys.argv[3],KEY))
    else:
        ap=argparse.ArgumentParser(description=__doc__);ap.add_argument("--reference",type=pathlib.Path,required=True);ap.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug")
        ap.add_argument("--case",choices=["positive","price","credential","claim","inbox","after-activation","controller-loss"]);a=ap.parse_args();run(a.reference.resolve(),a.bin.resolve(),a.case)

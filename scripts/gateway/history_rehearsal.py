#!/usr/bin/env python3
"""Reconcile a synthetic Easy database larger than 300 MiB with committed WAL rows and duplicate request IDs."""
import json, pathlib, shutil, sqlite3, subprocess, tempfile
from client_rehearsal import ROOT

def run():
    lab=ROOT/".build/debug/GatewayLab"
    with tempfile.TemporaryDirectory(prefix="ornetic-history-") as folder:
        vault=pathlib.Path(folder).resolve();root=vault/"easy";core=root/"cpa-core";auth=root/"accounts";history=root/"usage-records"
        for d in [core,auth,history]:d.mkdir(parents=True)
        values={"config-version":8,"server":{"host":"127.0.0.1","port":14450},"access":{"api-keys":["fictional-client"]},
                "management":{"secret-key":"fictional-management","disable-control-panel":True},"oauth":{"auth-dir":"../accounts"}}
        (core/"config.yaml").write_text(json.dumps(values))
        m=vault/"bindings.json";m.write_text("[]");m.chmod(0o600)
        db=sqlite3.connect(history/"usage.db")
        try:
            db.executescript("""
                PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
                CREATE TABLE usage_events(id INTEGER PRIMARY KEY, request_id TEXT, event_key TEXT, failed INTEGER,canceled INTEGER,
                    input_tokens INTEGER,output_tokens INTEGER,reasoning_tokens INTEGER,cache_read_tokens INTEGER,cache_creation_tokens INTEGER,total_tokens INTEGER);
                CREATE TABLE usage_inbox(status TEXT,raw_message TEXT);
                CREATE TABLE model_prices(model TEXT,cost REAL);
                CREATE TABLE archived_fixture(data BLOB);
                INSERT INTO archived_fixture VALUES(zeroblob(314572800));
                INSERT INTO model_prices VALUES('fictional',1);
                """)
            db.execute("pragma wal_checkpoint(truncate)")
            # All usage rows below are NEWER than the main database file.
            db.executemany("insert into usage_events values(?, 'same-request','same-event',?,?,?,?,?,?,?,?)", [
                (1,0,0,7,5,2,3,1,12),(2,1,0,2,3,1,0,0,5),(3,1,1,1,1,0,0,0,2)])
            db.executemany("insert into usage_inbox values(?,?)",[(s,"fixture-never-report-inbox-body") for s in ("pending","processed","process_failed")]);db.commit()
            def lab_run(cmd):return subprocess.check_output([lab,cmd,vault])
            lab_run("seed-import")
            summary=json.loads(lab_run("verify-history"))
            assert summary==dict(events=3,succeeded=1,failed=1,canceled=1,input=10,output=9,reasoning=3,cacheRead=3,cacheWrite=1,total=19,pendingInbox=1,failedInbox=1),summary
            assert (vault/"stage/import.sealed").stat().st_size < 1<<20
            chunks=list((vault/"stage/history").glob("*.sealed"))
            assert len(chunks)>1 and max(p.stat().st_size for p in chunks)<(4<<20)+128
            assert all(p.stat().st_mode&0o077==0 and b"fixture-never-report-inbox-body" not in p.read_bytes() for p in chunks)
            db.execute("update usage_inbox set status='processed' where status='pending'");db.commit()
            lab_run("seed-import");assert json.loads(lab_run("verify-history"))["pendingInbox"]==0
            assert db.execute("pragma wal_checkpoint(truncate)").fetchone()==(0,0,0)
            db.close()
            # Apple's SQLite may retain empty sidecar files. Assemble the completely
            # checkpointed fictional main file in a fresh directory to exercise an
            # installation that has none, without deleting any source sidecar.
            saved=root/"closed-fixture";history.rename(saved);history.mkdir()
            shutil.copy2(saved/"usage.db",history/"usage.db")
            assert not any(pathlib.Path(str(history/"usage.db")+suffix).exists() for suffix in ("-wal","-shm"))
            lab_run("seed-import")
            assert json.loads(lab_run("verify-history"))["events"]==3
            assert not any(pathlib.Path(str(history/"usage.db")+suffix).exists() for suffix in ("-wal","-shm"))
            for p in (vault/"stage/history").glob("*.sealed"):
                with p.open("r+b") as f:f.write(b"changed fixture")
            assert subprocess.run([lab,"verify-history",vault],capture_output=True).returncode!=0
            assert (history/"usage.db").is_file()
            print("PASS 300 MiB plus WAL: sealed chunk readback, all event and token totals, duplicate IDs, inbox backlog, restage, sidecar-free reopening, corruption refusal; source untouched.")
        finally:db.close()
if __name__=="__main__":run()

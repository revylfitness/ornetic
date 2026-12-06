#!/usr/bin/env python3
"""An imported key and an unmodified collector's hash of its new ID must join one history group."""
import hashlib, json, math, pathlib, sqlite3, subprocess, tempfile
from client_rehearsal import ROOT

def run():
    def sha(s): return hashlib.sha256(s.encode()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="ornetic-groups-") as tmp:
        vault=pathlib.Path(tmp).resolve(); source=vault/"easy"
        for p in ("accounts","cpa-core","usage-records"): (source/p).mkdir(parents=True)
        config={"config-version":8,"server":{"host":"127.0.0.1","port":18437},"management":{"secret-key":"fixture-management","disable-control-panel":True},
                "oauth":{"auth-dir":"../accounts"},"access":{"api-keys":["fixture-current"]}}
        (source/"cpa-core/config.yaml").write_text(json.dumps(config))
        bindings=vault/"bindings.json";bindings.write_text("[]");bindings.chmod(0o600)
        db=sqlite3.connect(source/"usage-records/usage.db")
        try:
            db.executescript("""
              PRAGMA journal_mode=WAL;
              CREATE TABLE usage_events(api_key_hash TEXT,api_group_key TEXT,model TEXT,service_tier TEXT,response_service_tier TEXT,
                input_tokens INTEGER,output_tokens INTEGER,cache_read_tokens INTEGER,cache_creation_tokens INTEGER,total_tokens INTEGER,reasoning_tokens INTEGER,failed INTEGER,canceled INTEGER,alias TEXT DEFAULT '',provider TEXT DEFAULT 'codex',executor_type TEXT DEFAULT '',auth_type TEXT DEFAULT '');
              CREATE TABLE usage_inbox(status TEXT);
              CREATE TABLE model_prices(model TEXT PRIMARY KEY,prompt_per_1m REAL,completion_per_1m REAL,cache_read_per_1m REAL,cache_creation_per_1m REAL,
                prompt_configured INTEGER,completion_configured INTEGER,cache_read_configured INTEGER,cache_creation_configured INTEGER,source TEXT);
              INSERT INTO model_prices VALUES('fixture-priced',2,8,1,3,1,1,1,1,'models.dev'),('fixture-free',0,0,0,0,1,1,1,1,'models.dev');
            """)
            def record(key,model,tier="",n=10,unkeyed=""):
                identity=sha(key) if key else ""
                db.execute("insert into usage_events(api_key_hash,api_group_key,model,service_tier,response_service_tier,input_tokens,output_tokens,cache_read_tokens,cache_creation_tokens,total_tokens,reasoning_tokens,failed,canceled) values(?,?,?,?,?,?,?,?,?,?,0,0,0)",(identity,identity or unkeyed,model,tier,"",n,4,2,1,n+4))
            def lab(verb):return subprocess.check_output([ROOT/".build/debug/GatewayLab",verb,vault],timeout=15)
            record("fixture-current","fixture-priced");record("retired-a","fixture-free")
            record("retired-b","missing");record("","missing",unkeyed="unrecorded-source")
            db.commit();lab("stage-only")
            first=json.loads(lab("history-groups"));((native,canonical),)=first["clients"].items()
            def row(doc):return next(g for g in doc["report"]["groups"] if g["id"]==canonical)
            assert row(first)["priced"]==1 and math.isclose(row(first)["estimatedUSD"],51/1e6)
            # This is exactly what the Easy collector records after hashing the private ID in a new queue row.
            record(native,"fixture-priced");record(native,"fixture-priced","priority");record(native,"fixture-priced",n=250000)
            db.commit();lab("stage-only");raw=lab("history-groups");second=json.loads(raw)
            assert first["clients"]==second["clients"] and second["report"]["priceRows"]==2
            groups=second["report"]["groups"];active=row(second)
            assert len(groups)==4 and active["events"]==4 and active["tokens"]==250046
            assert active["priced"]==4 and math.isclose(active["estimatedUSD"],500184/1e6)
            assert sum(g["events"] for g in groups)==7 and sum(g["priced"] for g in groups)==5
            assert sum(not g["hasKey"] for g in groups)==1
            assert not any(x.encode() in raw for x in ("fixture-current",sha("fixture-current"),"retired-a",sha("retired-a"),sha(native),"unrecorded-source"))
            db.execute("update model_prices set completion_per_1m=9 where model='fixture-priced'")
            db.commit();lab("stage-only");last=json.loads(lab("history-groups"))
            assert math.isclose(row(last)["estimatedUSD"],500200/1e6) and row(last)["tokens"]==active["tokens"]
            print("PASS current, retired and unkeyed history; original key and collected private ID join; explicit free vs unpriced, repricing, cache charges and tier selection.")
        finally:db.close()
if __name__=="__main__":run()

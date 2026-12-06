#!/usr/bin/env python3
"""Compare the destructive management FIFO without ever opening an installed queue."""
from __future__ import annotations
import argparse, contextlib, datetime, hashlib, http.client, http.server, json, pathlib, re, shutil, subprocess, tempfile, threading, time
from wire_rehearsal import Upstream, request_body
from client_rehearsal import NAMES, ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import ACCOUNTS, KEY, MANAGEMENT, PIN, Case, config, imported_fixture

OLD = "/v0/management/usage-queue"
NEW = "/v8/management/observability/usage/queue"

class MeterStub(Upstream):
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.server.calls += 1
        n = self.server.calls
        code = 400 if n == 3 else 200
        body = {"error":{"type":"invalid_request_error","message":"fixture-do-not-retain-input"}} if code != 200 else {
            "id":"msg-fixture","type":"message","role":"assistant","model":NAMES["claude"],"stop_reason":"end_turn",
            "content":[{"type":"text","text":"Fixture."}],"usage":{"input_tokens":n,"output_tokens":2}}
        out=json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(out)));self.end_headers();self.wfile.write(out)

def exercise(port, stub, candidate):
    stub.calls = 0
    def send(wanted=200):
        with contextlib.closing(http.client.HTTPConnection("127.0.0.1",port,timeout=3)) as c:
            c.request("POST","/v1/messages",request_body(),{"Authorization":"Bearer "+KEY,"Content-Type":"application/json"})
            res=c.getresponse();assert res.status==wanted,(res.status,res.read()[:90]);res.read()
    def get(path): return answer(port,path,MANAGEMENT)
    def pop(path,n):
        seen=[]
        for _ in range(40):
            status,rows=get(path)
            assert status==200 and isinstance(rows,list)
            seen.extend(rows)
            if len(seen)>=n: break
            time.sleep(.01)
        assert len(seen)==n,(len(seen),n)
        return seen
    assert get(NEW)==(200,[])
    send();send();send(400)
    assert answer(port,OLD+"?count=5",KEY)[0] in (401,403)
    for invalid in ["0","-2","none","999999999999999999999"]:
        assert get(OLD+"?count="+invalid)==(400,{"error":"count must be a positive integer"})
    first,=pop(NEW,1); other=pop(OLD+"?count=5",2)
    assert get(NEW)==(200,[])
    rows=[first,*other];ids=set(); equivalence=[]
    for n,row in enumerate(rows,1):
        assert row["model"]==NAMES["claude"] and row["endpoint"]=="POST /v1/messages"
        assert row["generate"] and row["stream"] is False and row["failed"]==(n==3)
        assert row["fail"]["status_code"]==(400 if n==3 else 200)
        assert row["request_id"] and row["execution_id"] and row["auth_index"] and row["alias"]==row["model"]
        assert row["execution_id"] not in ids;ids.add(row["execution_id"])
        stamp = re.sub(r"\.(\d+)",lambda m:"."+m[1][:6].ljust(6,"0"),row["timestamp"])
        assert datetime.datetime.fromisoformat(stamp.replace("Z","+00:00")).tzinfo
        tokens=row["tokens"]
        if n<3:assert (tokens["input_tokens"],tokens["output_tokens"],tokens["total_tokens"])==(n,2,n+2)
        if candidate:
            raw=json.dumps(row)
            assert all(v not in raw for v in [KEY,MANAGEMENT,"fixture-do-not-retain-input",*ACCOUNTS["claude"]])
        equivalence.append((row["failed"],row["fail"]["status_code"],tokens.get("total_tokens") if n<3 else None))
    send();time.sleep(1.15)
    assert get(OLD+"?count=5")== (200,[])
    return equivalence

def run(bindir,reference):
    with tempfile.TemporaryDirectory(prefix="ornetic-queue-") as tmp,http.server.ThreadingHTTPServer(("127.0.0.1",0),MeterStub) as stub:
        root=pathlib.Path(tmp).resolve();binary=root/"core";shutil.copy2(reference,binary)
        if hashlib.sha256(binary.read_bytes()).hexdigest()!=PIN:raise ValueError("Wrong reference")
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            base=f"http://127.0.0.1:{stub.server_port}";port=free_port();(root/"accounts").mkdir()
            conf=config(Case("queue","claude",0,1,rounds=0),port)
            conf["observability"]={"usage":{"usage-statistics-enabled":True,"redis-usage-queue-retention-seconds":1}}
            keys={"claude":[{"name":"fixture","base-url":base,"keys":[{"api-key":ACCOUNTS["claude"][0]}],"models":[{"name":NAMES["claude"],"alias":NAMES["claude"]}]}]}
            cf=root/"config.yaml";cf.write_text(json.dumps({**conf,"oauth":{"auth-dir":str(root/"accounts")},"api-keys":keys}))
            with service([*sandbox([stub.server_port],root,binary,allow_bind=True),binary,"-config",cf],root,
                         lambda _:port if answer(port,"/v1/models",KEY)[0]==200 else None,env(root)):
                expected=exercise(port,stub,False)
            vault=root/"ornetic-vault";imported_fixture(vault,base,conf,opaque_indices=True)
            worker=bindir/"OrneticGateway"
            def ready(p):
                r=json.loads((vault/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
            with service([*sandbox([stub.server_port],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],root,ready,env(root)) as candidate:
                assert exercise(candidate,stub,True)==expected
                history=json.loads(subprocess.check_output([ROOT/".build/debug/GatewayLab","activity",vault]))
                assert len(history)==4 and len({r["id"] for r in history})==4
            print("PASS both management routes: scope, invalid counts, FIFO across routes, success/failure metering, expiry; Swift history survives drains and keys stay private.")
        finally:stub.shutdown()

if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__);p.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");p.add_argument("--reference",type=pathlib.Path,required=True);a=p.parse_args();run(a.bin.resolve(),a.reference.resolve())

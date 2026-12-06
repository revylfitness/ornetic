#!/usr/bin/env python3
"""Serve the published panel in isolation, then prove all data operations still need a management key."""
import argparse, contextlib, hashlib, http.client, http.server, json, pathlib, shutil, subprocess, tempfile, threading
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import KEY, MANAGEMENT, PIN, Case, config, imported_fixture

DIGEST="d072c8de222dae4e3d4d0469d91e432e51574ee292e6e128df23f196d39da94a"
def req(port,method,path,key=None,body=None,headers=None):
    h=dict(headers or {})
    if key:h["Authorization"]="Bearer "+key
    if body is not None:h["Content-Type"]="application/json"
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1",port,timeout=4)) as c:
        c.request(method,path,body,h);r=c.getresponse();return r.status,r.read(),r.headers

def run(bindir,reference,panel):
    html=panel.read_bytes()
    assert hashlib.sha256(html).hexdigest()==DIGEST
    with tempfile.TemporaryDirectory(prefix="ornetic-panel-") as tmp,http.server.ThreadingHTTPServer(("127.0.0.1",0),http.server.BaseHTTPRequestHandler) as stub:
        root=pathlib.Path(tmp).resolve();core=root/"reference";shutil.copy2(reference,core)
        if hashlib.sha256(core.read_bytes()).hexdigest()!=PIN:raise ValueError("Wrong reference")
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            port=free_port();(root/"static").mkdir();(root/"static/management.html").write_bytes(html);(root/"accounts").mkdir()
            conf=config(Case("panel","claude",0,1,rounds=0),port);conf["management"]["disable-control-panel"]=False
            conf["server"]["server-id"]="171996ad-c202-4587-8b3f-be20b666fde1"
            cf=root/"config.yaml";cf.write_text(json.dumps({**conf,"oauth":{"auth-dir":str(root/"accounts")}}))
            def checks(p):
                status,body,h=req(p,"GET","/management.html");assert status==200 and body==html and "text/html" in h["Content-Type"]
                for route in ["/v8/management/config","/v8/management/config.yaml","/v8/management/server/server-id","/v8/management/credentials"]:
                    assert req(p,"GET",route,KEY)[0] in (401,403)
                    assert req(p,"GET",route,MANAGEMENT)[0]==200
                doc=answer(p,"/v8/management/config",MANAGEMENT)[1]
                assert doc["management"]["disable-control-panel"] is False
            with service([*sandbox([],root,core,allow_bind=True),core,"-config",cf],root,lambda _:port if answer(port,"/v1/models",KEY)[0]==200 else None,env(root)):
                checks(port)
            vault=root/"ornetic-vault";base=f"http://127.0.0.1:{stub.server_port}"
            imported_fixture(vault,base,conf,panel=html)
            shutil.rmtree(vault/"easy")
            worker=bindir/"OrneticGateway"
            def ready(p):
                r=json.loads((vault/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
            with service([*sandbox([],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],root,ready,env(root)) as p:
                checks(p)
                patch="/v8/management/config"
                assert req(p,"PATCH",patch,MANAGEMENT,json.dumps({"management":{"disable-control-panel":True}}))[0]==200
                assert req(p,"GET","/management.html")[0]==404
                assert req(p,"PATCH",patch,MANAGEMENT,json.dumps({"management":{"disable-control-panel":False}}))[0]==200
                asset=next(vault.glob("panel-*.html"));asset.write_bytes(b"fictional modified asset")
                assert req(p,"GET","/management.html")[0]==503
            print("PASS pinned panel bytes, separate management authentication, config and credential reads, offline disable/re-enable, changed asset rejected.")
        finally:stub.shutdown()

if __name__=="__main__":
    a=argparse.ArgumentParser(description=__doc__);a.add_argument("--reference",type=pathlib.Path,required=True);a.add_argument("--panel",type=pathlib.Path);a.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");o=a.parse_args();run(o.bin.resolve(),o.reference.resolve(),o.panel or o.reference.parent/"static/management.html")

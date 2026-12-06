#!/usr/bin/env python3
"""Real two-turn and lost-acknowledgement WebSockets against v8 and the native worker."""
import argparse, hashlib, json, os, pathlib, shutil, subprocess, tempfile, time
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import PIN
from provider_contracts import handshake
def run(reference,t3,bindir,only_http_reference=False):
    files=list((t3/"node_modules/.pnpm").glob("ws@8.22.0*/node_modules/ws"))
    assert files and json.loads((files[0]/"package.json").read_text())["version"]=="8.22.0"
    peer=ROOT/"scripts/gateway/socket_peer.cjs";node=pathlib.Path(shutil.which("node")).resolve()
    with tempfile.TemporaryDirectory(prefix="ornetic-socket-") as tmp:
        root=pathlib.Path(tmp).resolve(); binary=root/"reference";shutil.copy2(reference,binary)
        assert hashlib.sha256(binary.read_bytes()).hexdigest()==PIN
        e=dict(env(root),ORNETIC_WS_MODULE=str(files[0]))
        with service([*sandbox([],root,node,allow_bind=True),node,peer,"serve",root],root,
                     lambda _:int((root/"ready").read_text()),e) as upstream:
            def trace():return json.loads((root/"trace.json").read_bytes())
            base=f"http://127.0.0.1:{upstream}"
            for transport in (["http"] if only_http_reference else ["on","off","http"]):
                compression="off" if transport=="off" else "on"
                core=root/("easy-"+transport);core.mkdir();(core/"accounts").mkdir()
                port=free_port();config={"config-version":8,"server":{"host":"127.0.0.1","port":port},"management":{"secret-key":"fixture-management","disable-control-panel":True},
                    "access":{"api-keys":["fixture-model"]},"oauth":{"auth-dir":str(core/"accounts")},"upstream":{"codex":{"websocket-compression":compression=="on"}},
                    "api-keys":{"codex":[{"name":"fixture","base-url":base,"keys":[{"api-key":k,"websockets":transport!="http"} for k in ["fixture-o1","fixture-o2"]],"models":[{"name":"gpt-6.1-sol","alias":"gpt-6.1-sol"}]}]}}
                conf=core/"config.yaml";conf.write_text(json.dumps(config))
                vault=root/("ornetic-"+transport);vault.mkdir(mode=0o700)
                if not only_http_reference:subprocess.run([ROOT/".build/debug/GatewayLab","seed-socket-"+transport,vault],check=True)
                worker=bindir/"OrneticGateway"
                def ready(p):
                    row=json.loads((vault/"ready.json").read_bytes());return row["port"] if row["pid"]==p.pid else None
                for label,listener in [("v8",service([*sandbox([upstream],root,binary,allow_bind=True),binary,"-config",conf],core,
                        lambda _:port if answer(port,"/v1/models","fixture-model")[0]==200 else None,e)),
                    ("Swift",service([*sandbox([upstream],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],root,ready,e))]:
                    if only_http_reference and label=="Swift":continue
                    with listener as p:
                        assert handshake(p,"/v1/responses","wrong-key")[0] in (401,403)
                        for case in (["two","warm","loss"] if transport=="http" else ["two","loss"])+(["orphan"] if label=="Swift" else [])+(["pending"] if label=="Swift" and transport!="http" else []):
                            before=len(trace())
                            out=subprocess.run([*sandbox([p],root,node),node,peer,"client",root,str(p),case,compression],
                                env=e,cwd=root,capture_output=True,timeout=12)
                            calls=trace()[before:]
                            assert not out.returncode,(label,compression,case,out.stderr.decode(),calls)
                            evidence=json.loads(out.stdout)
                            if case=="orphan":assert calls==[] and "error" in evidence["types"];continue
                            if transport=="http":
                                if only_http_reference:
                                    print("Reference HTTP account sequence:",[row.get("account") for row in calls],flush=True)
                                assert all(c.get("http") and c["model"]=="gpt-6.1-sol" and not c.get("previous") for c in calls)
                                assert [c["markers"] for c in calls]==([["warm","two"]] if case=="warm" else [["one"],["one","assistant-one","drop" if case=="loss" else "two"]])
                                if case!="warm":
                                    assert (calls[0]["account"]==calls[1]["account"])==(label=="Swift"),calls
                                assert evidence["types"].count("response.completed")==(1 if case=="loss" else 2)
                                print("PASS",label,case,"HTTP-only account, verified transcript and zero replay",flush=True);continue
                            assert len(calls)==1,(label,case,calls)
                            assert calls[0]["extension"]=="permessage-deflate"
                            assert all(t["compressed"]==(compression=="on") for t in calls[0]["turns"])
                            if case=="pending":
                                stop=time.monotonic()+2
                                while not trace()[before].get("closed"):
                                    assert time.monotonic()<stop,"upstream survived client close"
                                    time.sleep(.02)
                                assert evidence["types"]==["response.created"] and [t["markers"] for t in calls[0]["turns"]]==[["hold"]]
                                print("PASS Swift",compression,"pong while pending; client close canceled the single provider turn",flush=True);continue
                            turns=calls[0]["turns"];assert [t["markers"] for t in turns]==[["one"],["drop" if case=="loss" else "two"]]
                            assert all(t["model"]=="gpt-6.1-sol" for t in turns) and not turns[0].get("previous") and turns[1]["previous"].startswith("resp_fixture")
                            assert evidence["types"].count("response.completed")==(1 if case=="loss" else 2)
                            ext=calls[0]["extension"]
                            print("PASS",label,compression,case,"one upstream session, two unique inputs; upstream compression:",ext or "off","written:",[t["compressed"] for t in turns],flush=True)
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("--reference",required=True,type=pathlib.Path);p.add_argument("--t3",required=True,type=pathlib.Path);p.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug")
    p.add_argument("--http-reference-only",action="store_true");a=p.parse_args();run(a.reference.resolve(),a.t3.resolve(),a.bin.resolve(),a.http_reference_only)

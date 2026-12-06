#!/usr/bin/env python3
"""Verify credential affinity on fictional xAI image/video jobs; outbound access is limited to the stub."""
import argparse, hashlib, http.server, json, pathlib, shutil, subprocess, tempfile, threading, time
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from panel_rehearsal import req
from retry_rehearsal import PIN, MANAGEMENT
KEY="fixture-media"; OTHER="fixture-other"; VIDEO="grok-imagine-video"; IMAGE="grok-imagine-image"
class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self,*_):pass
    def send(self,status,body):
        data=json.dumps(body).encode();self.send_response(status);self.send_header("Content-Type","application/json");self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
    def token(self):
        auth=self.headers.get("Authorization","")
        assert auth in ("Bearer fixture-xai-a","Bearer fixture-xai-b")
        return auth[-1]
    def do_POST(self):
        body=json.loads(self.rfile.read(int(self.headers["Content-Length"])));path=self.path.split("?")[0];key=self.token()
        self.server.calls.append((path,key,body))
        if "/images/" in path:self.send(200,{"created":1,"data":[{"b64_json":"Zml4dHVyZQ=="}]})
        else:
            job="job-"+str(len(self.server.jobs)+1);self.server.jobs[job]=key
            self.send(200,{"request_id":job})
    def do_GET(self):
        job=self.path.split("?")[0].split("/")[-1];key=self.token();self.server.calls.append((self.path,key,None))
        if self.server.jobs.get(job)!=key:self.send(404,{"error":{"message":"Unknown job"}})
        else:self.send(200,{"request_id":job,"status":"done","video":{"url":"https://media.invalid/fictional.mp4"}})
def exercise(port,stub,candidate):
    stub.jobs={};stub.calls=[]
    def post(path,body):
        st,data,_=req(port,"POST",path,KEY,json.dumps(body))
        assert st==200,(path,st,data[:256]);return json.loads(data)
    img=post("/v1/images/generations",{"model":IMAGE,"prompt":"Fixture still."})
    assert img["data"][0]["b64_json"]=="Zml4dHVyZQ==" and stub.calls[-1][0].endswith("/images/generations")
    effective=stub.calls[-1][2]
    assert effective["model"]==IMAGE and effective["prompt"]=="Fixture still."
    edit=post("/v1/images/edits",{"model":IMAGE,"prompt":"Fixture edit.","image":{"type":"image_url","url":"https://media.invalid/still.png"}})
    assert edit["data"][0]["b64_json"]=="Zml4dHVyZQ==" and stub.calls[-1][0].endswith("/images/edits")
    def job(path,body):return post(path,dict(model=VIDEO,**body))["request_id"]
    a=job("/v1/videos/generations",{"prompt":"Fixture A."})
    b=job("/v1/videos/generations",{"prompt":"Fixture B."})
    assert stub.jobs[a]!=stub.jobs[b],stub.calls
    for j in [b,a,b]:
        st,d,_=req(port,"GET","/v1/videos/"+j,KEY);assert st==200 and json.loads(d)["request_id"]==j
        assert stub.calls[-1][1]==stub.jobs[j]
    for path, extra in [("/v1/videos",{}),("/v1/videos/edits",{"video":{"url":"https://media.invalid/job.mp4"}}),
                        ("/v1/videos/extensions",{"video":{"url":"https://media.invalid/job.mp4"}})]:
        j=job(path,dict(prompt="Fixture.",**extra))
        suffix="/videos/generations" if path=="/v1/videos" else path[3:]
        assert stub.calls[-1][0].endswith(suffix) and j in stub.jobs
    if candidate:
        before=len(stub.calls)
        assert req(port,"GET","/v1/videos/"+a,OTHER)[0]==404
        assert req(port,"GET","/v1/videos/missing-fixture",KEY)[0]==404
        assert before==len(stub.calls)
        time.sleep(2.15);assert req(port,"GET","/v1/videos/"+a,KEY)[0]==404 and before==len(stub.calls)
    else:
        # The reference has a global binding: a different caller can resolve the same job.
        before=len(stub.calls)
        assert req(port,"GET","/v1/videos/"+a,OTHER)[0]==200 and len(stub.calls)==before+1
        # With no binding (expired or never issued) v8 dispatches a fresh lookup.
        time.sleep(2.15)
        for target in (a,"missing-fixture"):
            before=len(stub.calls);st,_,_=req(port,"GET","/v1/videos/"+target,KEY)
            assert len(stub.calls)>before and all(row[0].endswith("/"+target) for row in stub.calls[before:])
            assert st in (200,404),(target,st)
    return (effective.get("response_format"),effective.get("aspect_ratio"),effective.get("resolution"))
def run(bindir,reference):
    with tempfile.TemporaryDirectory(prefix="ornetic-media-") as tmp,http.server.ThreadingHTTPServer(("127.0.0.1",0),Provider) as stub:
        root=pathlib.Path(tmp).resolve();core=root/"reference";shutil.copy2(reference,core)
        if hashlib.sha256(core.read_bytes()).hexdigest()!=PIN:raise ValueError("Wrong reference")
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            port=free_port();base=f"http://127.0.0.1:{stub.server_port}";(root/"accounts").mkdir()
            cfg={"config-version":8,"server":{"host":"127.0.0.1","port":port},"management":{"secret-key":MANAGEMENT,"disable-control-panel":True},
                 "access":{"api-keys":[KEY,OTHER]},"oauth":{"auth-dir":str(root/"accounts")},"multimedia":{"video-result-auth-cache-ttl":"2s","disable-image-generation":False},
                 "api-keys":{"xai":[{"name":"fictional","base-url":base+"/v1","keys":[{"api-key":"fixture-xai-"+k} for k in ("a","b")],"models":[{"name":m,"alias":m} for m in (IMAGE,VIDEO)]}]}}
            cf=root/"config.yaml";cf.write_text(json.dumps(cfg))
            with service([*sandbox([stub.server_port],root,core,allow_bind=True),core,"-config",cf],root,lambda _:port if answer(port,"/v1/models",KEY)[0]==200 else None,env(root)):
                ref=exercise(port,stub,False)
            vault=root/"ornetic-vault";vault.mkdir(mode=0o700);subprocess.run([ROOT/".build/debug/GatewayLab","seed-media",vault],check=True)
            worker=bindir/"OrneticGateway"
            def ready(p):
                r=json.loads((vault/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
            with service([*sandbox([stub.server_port],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],root,ready,env(root)) as p:
                actual=exercise(p,stub,True)
            assert actual==ref,(actual,ref)
            print("PASS xAI image bytes and request defaults; two video jobs rotate credentials and status reads return to their issuer. Pinned v8 dispatched expired, unknown and cross-client lookups; Swift returned 404 without contacting any account.")
        finally:stub.shutdown()
if __name__=="__main__":
    ap=argparse.ArgumentParser(description=__doc__);ap.add_argument("--reference",type=pathlib.Path,required=True);ap.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");a=ap.parse_args();run(a.bin.resolve(),a.reference.resolve())

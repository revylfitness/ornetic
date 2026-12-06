#!/usr/bin/env python3
"""Compare Codex image routes and an explicitly requested Responses image tool, with a loopback provider."""
import argparse, hashlib, http.server, json, pathlib, shutil, subprocess, tempfile, threading
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from panel_rehearsal import req
from retry_rehearsal import PIN

CLIENT="fictional-image-client"; TOKEN="fictional-image-account"
MODEL="gpt-image-2"; CHAT="gpt-6.1-sol"; PIXELS="Zml4dHVyZS1pbWFnZQ=="
class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self,*_):pass
    def reply(self,status,body,mime):
        self.send_response(status);self.send_header("Content-Type",mime);self.send_header("Content-Length",str(len(body)));self.end_headers();self.wfile.write(body)
    def do_POST(self):
        body=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.headers.get("authorization")=="Bearer "+TOKEN
        path=self.path.split("?")[0];self.server.trace.append((path,body))
        if body.get("prompt")=="fixture refusal":
            self.reply(429,b'{"error":{"type":"rate_limit_error","message":"fictional provider detail"}}',"application/json");return
        if path.endswith("/responses"):
            item={"id":"ig_fixture","type":"image_generation_call","status":"completed","result":PIXELS}
            response={"id":"resp_fixture","object":"response","model":CHAT,"created_at":1,"status":"completed","output":[item],"usage":{"input_tokens":3,"output_tokens":2}}
            events=[{"type":"response.output_item.done","item":item,"output_index":0},{"type":"response.completed","response":response}]
        elif not body.get("stream"):
            self.reply(200,json.dumps({"created":1,"data":[{"b64_json":PIXELS}],"usage":{"total_tokens":5}}).encode(),"application/json");return
        else:
            prefix="image_generation" if path.endswith("generations") else "image_edit"
            events=[{"type":prefix+".partial_image","b64_json":PIXELS,"partial_image_index":0},
                    {"type":prefix+".completed","b64_json":PIXELS}]
        data="".join("event: "+ev["type"]+"\ndata: "+json.dumps(ev)+"\n\n" for ev in events).encode()
        self.reply(200,data,"text/event-stream")
def exercise(p,stub,reference):
    results=[]
    for suffix,body in [("images/generations",{"prompt":"fictional still","size":"1024x1024"}),
                        ("images/edits",{"model":MODEL,"prompt":"fictional edit","images":[{"image_url":"data:image/png;base64,"+PIXELS}]}),
                        ("images/generations",{"model":MODEL,"prompt":"fictional still","stream":True}),
                        ("images/edits",{"model":MODEL,"prompt":"fictional edit","images":[{"image_url":"data:image/png;base64,"+PIXELS}],"stream":True}),
                        ("responses",{"model":CHAT,"input":[{"role":"user","content":"fictional still"}],"tools":[{"type":"image_generation","quality":"low"}],"stream":True})]:
        before=len(stub.trace);status,raw,headers=req(p,"POST","/v1/"+suffix,CLIENT,json.dumps(body))
        assert status==200 and len(stub.trace)==before+1,(suffix,status,raw[:240],stub.trace[before:])
        path,sent=stub.trace[-1];assert path.endswith("/"+suffix),path
        if body.get("stream"):
            out=[json.loads(line[5:]) for line in raw.splitlines() if line.startswith(b"data:") and line[5:].strip()!=b"[DONE]"]
            assert out and "text/event-stream" in headers["Content-Type"]
            if suffix=="responses":
                assert out[-1]["response"]["output"][0]["result"]==PIXELS and sent["tools"]==body["tools"]
                usage=out[-1]["response"]["usage"]
                # The stub omits details. Easy fills in zeros; Ornetic preserves unknown values.
                for key,field in (("input_tokens_details","cached_tokens"),("output_tokens_details","reasoning_tokens")):
                    assert usage.pop(key,None)==({field:0} if reference=="v8" else None)
            else:assert out[-1]["b64_json"]==PIXELS
        else:
            out=json.loads(raw);assert out["data"][0]["b64_json"]==PIXELS
        # Compare the entire dedicated payload and returned image data. The text API has other provider-specific defaults.
        fields={k:sent.get(k) for k in ("model","tools","stream")} if suffix=="responses" else {k:v for k,v in sent.items() if k!="prompt_cache_key"}
        results.append((suffix,fields,out))
        print("PASS",reference,suffix,"stream" if body.get("stream") else "JSON",flush=True)
    before=len(stub.trace);status,_,_=req(p,"POST","/v1/images/generations",CLIENT,json.dumps({"prompt":"fixture refusal","model":MODEL}))
    assert status==429 and len(stub.trace)==before+1,(status,len(stub.trace)-before)
    return results
def run(reference,bindir,reference_only=False):
    with tempfile.TemporaryDirectory(prefix="ornetic-images-") as tmp,http.server.ThreadingHTTPServer(("127.0.0.1",0),Provider) as stub:
        root=pathlib.Path(tmp).resolve();binary=root/"reference";shutil.copy2(reference,binary)
        assert hashlib.sha256(binary.read_bytes()).hexdigest()==PIN;threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            base=f"http://127.0.0.1:{stub.server_port}";stub.trace=[];port=free_port();(root/"accounts").mkdir()
            conf={"config-version":8,"server":{"host":"127.0.0.1","port":port},"management":{"secret-key":"fictional-management","disable-control-panel":True},
                  "routing":{"retry":{"request-retry":0}},"oauth":{"auth-dir":str(root/"accounts")},"access":{"api-keys":[CLIENT]},
                  "multimedia":{"disable-image-generation":False},"api-keys":{"codex":[{"name":"fixture","base-url":base+"/v1","keys":[{"api-key":TOKEN}],
                  "models":[{"name":m,"alias":m} for m in (MODEL,CHAT)]}]}}
            cfg=root/"config.yaml";cfg.write_text(json.dumps(conf))
            with service([*sandbox([stub.server_port],root,binary,allow_bind=True),binary,"-config",cfg],root,
                         lambda _:port if answer(port,"/v1/models",CLIENT)[0]==200 else None,env(root)):
                expected=exercise(port,stub,"v8")
            if reference_only:return
            vault=root/"ornetic-images";vault.mkdir(mode=0o700);subprocess.run([ROOT/".build/debug/GatewayLab","seed-images",vault],check=True)
            worker=bindir/"OrneticGateway"
            def ready(p):
                r=json.loads((vault/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
            with service([*sandbox([stub.server_port],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],root,ready,env(root)) as p:
                actual=exercise(p,stub,"Swift")
            for a,b in zip(actual,expected):assert a==b,(a,b)
            print("PASS Codex direct images, edits, partial/final events, explicit Responses image tool and single dispatch on refusal. Easy fills absent token details with zero; Swift preserves their absence.")
        finally:stub.shutdown()
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("--reference",type=pathlib.Path,required=True);p.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");p.add_argument("--reference-only",action="store_true")
    a=p.parse_args();run(a.reference.resolve(),a.bin.resolve(),a.reference_only)

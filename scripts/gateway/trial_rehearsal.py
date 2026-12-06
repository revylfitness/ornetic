#!/usr/bin/env python3
"""Five-minute admission journal on real TCP, four fictional accounts. No public network or live auth store."""
import contextlib, json, pathlib, subprocess, sys, tempfile, threading, time
from client_rehearsal import service
from http_rehearsal import Upstream, http, api, request, calls, mg, model, root, lab
binpath=pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/".build/debug"
class Healthy(Upstream):
    def handle_fake(self):
        if getattr(self.server,"refuse_model",False) and self.path.endswith("/responses"):
            self.rfile.read(int(self.headers.get("content-length","0")))
            self.server.refusals += 1
            self.send_response(429);self.send_header("Content-Length","0");self.end_headers();return
        if self.headers.get("authorization")=="Bearer fixture-c2":self.headers.replace_header("authorization","Bearer fixture-c1")
        super().handle_fake()
def run():
    with http.server.ThreadingHTTPServer(("127.0.0.1",0),Healthy) as stub:
        t=threading.Thread(target=stub.serve_forever,daemon=True);t.start()
        try:
            for failure in [None,"duplicate","unrelated-chat","wrong-effort","old-marker","reported-model","provider-tool","stream-tool","rate-limit","credit","media","queue"]:
                stub.refuse_model=failure=="rate-limit";stub.refusals=0
                stub.reported_model="fictional-unselected-model" if failure=="reported-model" else None
                stub.return_tool=failure in ("provider-tool","stream-tool")
                with tempfile.TemporaryDirectory(prefix="ornetic-trial-") as folder:
                    tmp=pathlib.Path(folder)
                    def ctl(name):return subprocess.check_output([lab,name,tmp],text=True).strip()
                    ctl("seed");marker=ctl("trial")
                    def ready(p):
                        r=json.loads((tmp/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
                    with service([binpath/"OrneticGateway","--rehearsal",tmp,"http://127.0.0.1:"+str(stub.server_port),"0"],tmp,ready) as port:
                        ctl("dispatch-limits");assert len(request(port,"/v0/management/auth-files",mg)[1]["files"])==4
                        if failure=="duplicate":assert request(port,"/v0/management/auth-files",mg)[0]!=200
                        elif failure in ("media","queue"):
                            before=len(calls)
                            if failure=="media": assert request(port,"/v1/videos/generations",model,{"model":"grok-imagine-video","prompt":"Fixture."})[0]!=200
                            else: assert request(port,"/v0/management/usage-queue",mg)[0]!=200
                            assert len(calls)==before
                        elif failure=="credit":
                            before=len(calls);assert api(port,"o1","https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume","POST",{"credit_id":"f","redeem_request_id":"519d5243-011a-5b7b-91f3-44d85f095705"})[0]!=200 and len(calls)==before
                        else:
                            for name in ["c1","c2","c3","o1"]:
                                target="https://chatgpt.com/backend-api/wham/usage" if name=="o1" else "https://api.anthropic.com/api/oauth/usage"
                                assert api(port,name,target)[1]["status_code"]==200
                            ctl("confirm-limits");ctl("dispatch-codex")
                            before=len(calls)
                            prompt="unrelated" if failure=="unrelated-chat" else marker
                            if failure=="old-marker":
                                prompt=[{"role":"user","content":marker},{"role":"assistant","content":"previous answer"},{"role":"system","content":"fixture context"}]
                            payload={"model":"gpt-6.1-sol","input":prompt,"reasoning":{"effort":"medium" if failure=="wrong-effort" else "xhigh"}}
                            if failure=="stream-tool":
                                try:
                                    r=request(port,"/v1/responses",model,{**payload,"stream":True})
                                except (http.client.IncompleteRead,ConnectionResetError):
                                    r=(502,None)
                            else:r=request(port,"/v1/responses",model,payload)
                            if failure=="rate-limit":
                                assert r[0]!=200 and stub.refusals==1 and json.loads(ctl("model-receipts"))=={}
                            elif failure in ("reported-model","provider-tool","stream-tool"):
                                assert r[0]!=200 and len(calls)==before+1 and json.loads(ctl("model-receipts"))=={}
                            elif failure:assert r[0]!=200 and len(calls)==before
                            else:
                                assert r[1]["status"]=="completed";ctl("confirm-codex");ctl("dispatch-claude")
                                r=request(port,"/v1/messages",model,{"model":"opus","messages":[{"role":"user","content":marker}],"max_tokens":8});assert r[1]["stop_reason"]=="end_turn"
                                ctl("confirm-claude");ctl("commit")
                        assert ctl("journal")==("restoring" if failure else "committed")
                        print("PASS provisional trial:",failure or "three independent driver confirmations")
        finally:stub.shutdown()
if __name__=="__main__":run()

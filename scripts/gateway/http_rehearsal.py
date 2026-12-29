#!/usr/bin/env python3
"""Run the packaged Swift worker against fictional providers; no live gateway or account traffic."""
import contextlib, http.client, http.server, json, os, pathlib, signal, socket, subprocess, sys, tempfile, threading, time, urllib.parse
root = pathlib.Path(__file__).resolve().parents[2]
bindir = pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/".build/debug"
lab = pathlib.Path(os.environ.get("ORNETIC_FIXTURE_BUILDER", str(root/".build/debug/GatewayLab")))
calls = []
lock = threading.Lock()
class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def do_GET(self): self.handle_fake()
    def do_POST(self): self.handle_fake()
    def handle_fake(self):
        data = self.rfile.read(int(self.headers.get("content-length",0)))
        obj = ({k:v[0] for k,v in urllib.parse.parse_qs(data.decode()).items()} if self.headers.get("content-type","").startswith("application/x-www-form-urlencoded") else json.loads(data)) if data else {}
        with lock: calls.append((self.path,self.headers.get("Authorization"),obj))
        code, typ, out = 200, "application/json", {}
        path_only = urllib.parse.urlsplit(self.path).path
        if path_only.endswith("/oauth/token"): out={"access_token":"fictional-renewed","refresh_token":"fictional-next-"+obj["grant_type"],"expires_in":3600,"token_type":"Bearer"}
        elif path_only == "/api.anthropic.com/v1/models":
            if getattr(self.server, "catalog_outage", False): code = 503
            else: out = {"data": [{"id": "claude-opus-5-6"}, {"id": "claude-sonnet-5-6"}]}
        elif path_only == "/chatgpt.com/backend-api/codex/models": out = {"models": [{"slug": "gpt-6.1-sol"}]}
        elif path_only.endswith("/usage") and self.headers.get("Authorization") == "Bearer fixture-c2": code,out=429,{"reason":"fixture limit"}
        elif path_only.endswith("/rate-limit-reset-credits/consume"): out={"code":"already_redeemed"}
        elif path_only.endswith("/rate-limit-reset-credits"): out={"credits":[]}
        elif "/wham/usage" in path_only: out={"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":23,"reset_at":2147483647}}}
        elif "/oauth/usage" in path_only: out={"five_hour":{"utilization":14,"resets_at":None}}
        elif path_only.endswith("count_tokens"): out={"input_tokens":3}
        elif path_only.endswith("/messages"):
            if obj.get("stream"):
                typ="text/event-stream"; out=b'event: content_block_delta\ndata: {"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"abc"}}\n\n'
                if obj.get("max_tokens") != 7: out+=b'event: message_stop\ndata: {"type":"message_stop"}\n\n'
            else: out={"id":"fixture","type":"message","model":obj["model"],"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}
        elif path_only.endswith("/responses") and obj.get("input")=="fixture-rate-limited":
            code,out=429,{"error":"fictional rate limit"}
        elif path_only.endswith("/responses"):
            typ="text/event-stream"
            output=[{"type":"function_call","name":"fictional"}] if getattr(self.server,"return_tool",False) else []
            event={"type":"response.completed","response":{"id":"r","object":"response","status":"completed","output":output,"model":getattr(self.server,"reported_model",None) or obj["model"]}}
            out=("event: response.completed\ndata: "+json.dumps(event)+"\n\n").encode()
        elif "retrieveUserQuotaSummary" in self.path: out={"buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.75,"resetTime":"2099-01-01T00:00:00Z"}]}
        elif "userinfo" in self.path: out={"id":"fixture"}
        elif "/v1/billing" in self.path: out={"config":{"creditUsagePercent":40,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2099-01-01T00:00:00Z"}}}
        else: code=404
        if not isinstance(out,bytes):out=json.dumps(out).encode()
        self.send_response(code);self.send_header("Content-Type",typ);self.send_header("Content-Length",str(len(out)));self.end_headers()
        with contextlib.suppress(BrokenPipeError,ConnectionResetError):self.wfile.write(out)
def request(port,path,key,body=None):
    c=http.client.HTTPConnection("127.0.0.1",port,timeout=5)
    try:
        c.request("GET" if body is None else "POST",path,None if body is None else json.dumps(body),{"Authorization":"Bearer "+key,"Content-Type":"application/json","Connection":"close"})
        r=c.getresponse();raw=r.read();return r.status,(json.loads(raw) if "application/json" in (r.getheader("content-type") or "") else raw)
    finally:c.close()
mg,model="fixture-management","fixture-model"
def api(port,idx,target,method="GET",data=None):
    b={"auth_index":"idx-"+idx,"method":method,"url":target,"header":{"Authorization":"Bearer $TOKEN$","Host":"not-forwarded.invalid"}}
    if data is not None:b["data"]=json.dumps(data)
    return request(port,"/v0/management/api-call",mg,b)
def run():
    server=http.server.ThreadingHTTPServer(("127.0.0.1",0),Upstream); server.daemon_threads=True
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start();stub="http://127.0.0.1:"+str(server.server_port)
    try:
        with tempfile.TemporaryDirectory(prefix="ornetic-gateway-") as d:
            p=pathlib.Path(d); subprocess.run([lab,"seed",p],check=True)
            def start(port=0): return subprocess.Popen([bindir/"OrneticGateway","--rehearsal",p,stub,str(port)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            def ready(proc):
                end=time.monotonic()+8
                while time.monotonic()<end:
                    if proc.poll() is not None:raise RuntimeError("worker exited before ready")
                    try:
                        j=json.loads((p/"ready.json").read_bytes())
                        if j["pid"]==proc.pid:return j
                    except (FileNotFoundError,ValueError):pass
                    time.sleep(.03)
                raise TimeoutError("no worker handshake")
            t=time.monotonic(); first=start()
            try:
                saved=ready(first); port=saved["port"]; assert port not in (0,8317)
                print("PASS real Swift listener ready in %.3fs on an ephemeral port"%(time.monotonic()-t))
                if os.environ.get("ORNETIC_T3_CHECKOUT"):
                    checkout=pathlib.Path(os.environ["ORNETIC_T3_CHECKOUT"]).resolve()
                    assert subprocess.check_output(["git","-C",checkout,"rev-parse","HEAD"],text=True).strip()=="ca81b7b97a1c4b91e5ac25768d0f6629f37732fd"
                    app=checkout/"apps/server"; src=app/"src/usage"
                    with tempfile.NamedTemporaryFile(prefix="ornetic-",suffix=".test.ts",dir=src) as f:
                        f.write((root/"scripts/gateway/t3-fixture.test.ts").read_bytes());f.flush()
                        subprocess.run([app/"node_modules/.bin/vp","test","run",str(src/"cliproxyApi.test.ts"),f.name],cwd=app,env=dict(os.environ,ORNETIC_TEST_PORT=str(port)),check=True,timeout=45)
                dup=start(); assert dup.wait(6)!=0
                assert request(port,"/v1/models",mg)[0]==401 and request(port,"/v0/management/auth-files",model)[0]==401
                accounts=request(port,"/v0/management/auth-files",mg)[1]["files"]; assert len(accounts)==6
                assert all(isinstance(a["id"],str) and isinstance(a["auth_index"],str) for a in accounts)
                assert request(port,"/v0/management/auth-files/models?name=g1.json",mg)[0]==503
                c3_status,c3_body=request(port,"/v0/management/auth-files/models?name=c3.json",mg)
                assert c3_status==200 and {"id":"claude-opus-5-5"} in c3_body["models"]
                assert request(port,"/v0/management/auth-files/models?name=c1.json",mg)[1]["models"]==[{"id":"claude-opus-5-5"}]
                u="https://api.anthropic.com/api/oauth/usage"; assert api(port,"c2",u)[1]["status_code"]==429
                assert json.loads(api(port,"c1",u)[1]["body"])["five_hour"]["utilization"]==14
                assert api(port,"o1","https://chatgpt.com/backend-api/wham/usage")[1]["status_code"]==200
                before=len(calls); assert api(port,"o1","https://elsewhere.invalid/")[0]==403 and len(calls)==before
                print("PASS separate credentials, public account identities, model discovery, partial failure and destination restrictions")
                for _ in range(3):
                    assert request(port,"/v1/messages",model,{"model":"opus","max_tokens":8,"messages":[]})[1]["model"]=="claude-opus-5-5"
                assert [c[1] for c in calls if urllib.parse.urlsplit(c[0]).path.endswith("/messages")][-3:]==["Bearer fixture-c1","Bearer fixture-c2","Bearer fixture-c3"]
                status,stream=request(port,"/v1/messages",model,{"model":"opus","stream":True,"max_tokens":8,"messages":[]});assert status==200 and b"message_stop" in stream
                req={"model":"gpt-6.1-sol","input":"fictional","reasoning":{"effort":"xhigh"}}
                assert request(port,"/v1/responses",model,req)[1]["status"]=="completed"
                assert calls[-1][2]["reasoning"]["effort"]=="xhigh"
                assert b"response.completed" in request(port,"/v1/responses",model,{**req,"stream":True})[1]
                count=len(calls)
                try: request(port,"/v1/messages",model,{"model":"opus","stream":True,"max_tokens":7})
                except (http.client.IncompleteRead,ConnectionResetError):pass
                assert len(calls)==count+1
                log=json.loads(subprocess.check_output([lab,"activity",p]));assert any(x["outcome"]=="interrupted" for x in log)
                assert "fictional" not in json.dumps(log) and "fixture-model" not in json.dumps(log)
                print("PASS round robin, alias, reasoning, tool deltas, nonstream conversion, truncated stream without replay")
                def cooling(disabled):
                    config="/v8/management/config"
                    c=http.client.HTTPConnection("127.0.0.1",port,timeout=5)
                    try:
                        headers={"Authorization":"Bearer "+mg,"Content-Type":"application/json"}
                        c.request("GET",config,headers=headers);res=c.getresponse();res.read()
                        assert res.status==200 and (etag:=res.getheader("ETag"))
                        headers["If-Match"]=etag
                        c.request("PATCH",config,json.dumps({"server":{"port":port},"routing":{"cooldown":{"disable-cooling":disabled}}}),headers)
                        res=c.getresponse();res.read();assert res.status==200
                    finally:c.close()
                limited={**req,"input":"fixture-rate-limited"}
                cooling(True)
                assert request(port,"/v1/responses",model,limited)[0]==429 and request(port,"/v1/responses",model,req)[0]==200
                cooling(False)
                assert request(port,"/v1/responses",model,req)[0]==200 and request(port,"/v1/responses",model,limited)[0]==429
                previous=len(calls)
                assert request(port,"/v1/responses",model,req)[0]==503 and len(calls)==previous
                print("PASS disabled cooldown leaves the next request eligible; enabled cooldown pauses only the refused account")
                credit="https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"
                data={"redeem_request_id":"519d5243-011a-5b7b-91f3-44d85f095705","credit_id":"fixture"}
                for _ in range(2): assert json.loads(api(port,"o1",credit,"POST",data)[1]["body"])["code"]=="already_redeemed"
                assert calls[-1][2]==calls[-2][2]==data
                assert request(port,"/v0/management/reset-quota",mg,{"auth_index":"idx-o1"})[0]==200
                print("PASS fictional credit ID preserved; account-specific cooldown reset")
            finally:
                first.terminate();first.wait(6)
            with socket.socket() as other:
                other.bind(("127.0.0.1",0));other.listen()
                blocked=start(other.getsockname()[1]);assert blocked.wait(8)!=0
            again=start(port)
            try:
                second=ready(again);assert second["generation"]!=saved["generation"] and second["instance"]==saved["instance"]
                assert request(port,"/v0/management/auth-files",mg)[1]["files"]==accounts
                print("PASS unknown listener left alone; identity and keys survive real worker restart")
            finally:again.terminate();again.wait(6)
    finally:server.shutdown();server.server_close()
if __name__=="__main__":run()

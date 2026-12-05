#!/usr/bin/env python3
"""Exercise the pinned, real clients on loopback. No real account, T3 setting or provider is used."""
import argparse, hashlib, contextlib, http.client, http.server, json, os, pathlib, shutil, socket, subprocess, tempfile, threading, time

ROOT = pathlib.Path(__file__).resolve().parents[2]
TEXT = "Ornetic fixture received."
EXPECTED = {"claude": "2.1.332", "codex": "0.172.0"}
NAMES = {"claude": "claude-opus-5-5", "codex": "gpt-6.1-sol"}
class Stub(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        model = body.get("model")
        self.server.trace.append((self.path.split("?")[0], model, body.get("reasoning", {}).get("effort")))
        if self.path.split("?")[0].endswith("/messages"):
            msg = {"id":"msg_fixture","type":"message","role":"assistant","model":model,"content":[],"stop_reason":None,"stop_sequence":None,"usage":{"input_tokens":4,"output_tokens":0}}
            evs = [("message_start",{"message":msg}),("content_block_start",{"index":0,"content_block":{"type":"text","text":""}}),("content_block_delta",{"index":0,"delta":{"type":"text_delta","text":TEXT}}),("content_block_stop",{"index":0}),("message_delta",{"delta":{"stop_reason":"end_turn","stop_sequence":None},"usage":{"output_tokens":4}}),("message_stop",{})]
        elif self.path.endswith("/responses"):
            content={"type":"output_text","text":TEXT,"annotations":[]}
            item={"id":"msg_fixture","role":"assistant","type":"message","status":"completed","content":[content]}
            response={"id":"resp_fixture","object":"response","created_at":1,"model":model,"status":"completed","output":[item],"usage":{"input_tokens":4,"output_tokens":4,"total_tokens":8}}
            evs=[("response.created",{"response":dict(response,status="in_progress",output=[])}),("response.output_item.added",{"output_index":0,"item":dict(item,status="in_progress",content=[])}),("response.content_part.added",{"output_index":0,"content_index":0,"item_id":item["id"],"part":dict(content,text="")}),("response.output_text.delta",{"item_id":item["id"],"output_index":0,"content_index":0,"delta":TEXT}),("response.output_text.done",{"item_id":item["id"],"output_index":0,"content_index":0,"text":TEXT}),("response.output_item.done",{"output_index":0,"item":item}),("response.completed",{"response":response})]
        else:
            self.send_error(404);return
        out="".join("event: "+name+"\ndata: "+json.dumps(dict(data,type=name))+"\n\n" for name,data in evs).encode()
        self.send_response(200);self.send_header("Content-Type","text/event-stream");self.send_header("Content-Length",str(len(out)));self.end_headers()
        with contextlib.suppress(OSError):self.wfile.write(out)

def sandbox(ports, temp, binary=None, allow_bind=False):
    # Prevent accidental fallback to any live provider, loopback proxy, login store or Keychain.
    home=pathlib.Path.home()
    q=lambda v:json.dumps(str(v))
    p=["(version 1)","(allow default)","(deny network-outbound)","(deny network-bind)",
       "(deny mach-lookup (global-name \"com.apple.securityd\"))",
       "(deny file-write* (subpath "+q(home)+"))",
       "(deny file-read* (subpath "+q(home/".codex")+") (regex "+q("^"+str(home).replace(".","\\.")+"/\\.claude([^/]*)($|/)")+") (subpath "+q(home/"Library/Keychains")+") (subpath "+q(home/"Library/Application Support/com.cpa.gui")+") (subpath "+q(home/".t3/userdata")+"))",
       "(allow file-read* file-write* (subpath "+q(temp)+"))"]
    if binary: p.append("(allow file-read* (subpath "+q(binary.resolve().parent)+"))")
    for port in ports:
        assert port > 1023 and port != 8317
        p.append('(allow network-outbound (remote ip "localhost:%d"))'%port)
    if allow_bind:p.append('(allow network-bind (local ip "localhost:*"))')
    return ["/usr/bin/sandbox-exec","-p","\n".join(p)]

def env(folder):
    return {"HOME":str(folder),"PATH":"/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin","TMPDIR":str(folder),"LANG":"en_US.UTF-8","TERM":"dumb","NO_COLOR":"1","DISABLE_TELEMETRY":"1","DISABLE_AUTOUPDATER":"1","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1"}

def cli(name, port, directory, stub, prompt="Reply with fixture confirmation."):
    folder=directory/name;folder.mkdir(); base=f"http://127.0.0.1:{port}"
    binary=pathlib.Path(shutil.which(name)).resolve(); e=env(folder); prefix=sandbox([port],directory,binary)
    version=subprocess.check_output([*prefix,binary,"--version"],env=e,cwd=folder,text=True)
    if EXPECTED[name] not in version.split():raise RuntimeError("Wrong client version: "+version.strip())
    if name=="claude":
        profile=folder/"config";profile.mkdir();e.update(CLAUDE_CONFIG_DIR=str(profile))
        (profile/"settings.json").write_text(json.dumps({"model":"opus","env":{"ANTHROPIC_BASE_URL":base,"ANTHROPIC_AUTH_TOKEN":"fixture-model","ANTHROPIC_DEFAULT_OPUS_MODEL":NAMES[name]}}))
        args=["--print","--tools","","--strict-mcp-config","--no-session-persistence","--output-format","text",prompt]
    else:
        e.update(CODEX_HOME=str(folder))
        (folder/"config.toml").write_text('model = "gpt-6.1-sol"\nmodel_provider = "cpa-gui"\nmodel_reasoning_effort = "xhigh"\n[model_providers.cpa-gui]\nname = "cpa-gui"\nwire_api = "responses"\nbase_url = "'+base+'/v1"\nexperimental_bearer_token = "fixture-model"\n')
        args=["exec","--skip-git-repo-check","--ephemeral","--sandbox","read-only",prompt]
    start=len(stub.trace)
    result=subprocess.run([*prefix,binary,*args],env=e,cwd=folder,stdin=subprocess.DEVNULL,capture_output=True,timeout=48)
    calls=[x for x in stub.trace[start:] if x[0].endswith(("/messages","/responses"))]
    if result.returncode or TEXT not in result.stdout.decode(errors="replace") or not calls:
        # Only fictional settings and a sandboxed client can reach this diagnostic.
        raise RuntimeError(f"{name}: exit={result.returncode}, fixture routes={calls}; "+(result.stdout+result.stderr)[-1800:].decode(errors="replace"))
    if not any(x[1]==NAMES[name] and (name=="claude" or x[2]=="xhigh") for x in calls): raise RuntimeError(f"Unexpected model/effort: {calls}")
    return [(x[0].split("/")[-1],x[1],x[2]) for x in calls]

def free_port():
    with socket.socket() as s:s.bind(("127.0.0.1",0));return s.getsockname()[1]
def answer(port,path,key):
    c=http.client.HTTPConnection("127.0.0.1",port,timeout=.4)
    try:
        c.request("GET",path,headers={"Authorization":"Bearer "+key});r=c.getresponse();return r.status,json.loads(r.read())
    finally:c.close()
@contextlib.contextmanager
def service(args,folder,ready,environment=None):
    with tempfile.TemporaryFile() as log:
        proc=subprocess.Popen(args,env=environment,cwd=folder,stderr=log,stdout=log)
        try:
            for _ in range(160):
                if proc.poll() is not None:break
                try:val=ready(proc)
                except (FileNotFoundError,ConnectionError,OSError,ValueError):val=None
                if val:yield val;return
                time.sleep(.05)
            log.seek(0);raise RuntimeError("Fixture service failed to start: "+log.read()[-700:].decode(errors="replace"))
        finally:
            if proc.poll() is None:proc.terminate()
            try:proc.wait(5)
            except subprocess.TimeoutExpired:proc.kill();proc.wait()

def run(bindir,reference):
    if reference:
        with reference.open("rb") as f: digest=hashlib.file_digest(f,"sha256").hexdigest() if hasattr(hashlib,"file_digest") else hashlib.sha256(f.read()).hexdigest()
        if digest != "5104191e63ad738f459b33cd492c43b61356302b9b1498f9e9ef416b5d910b12":raise ValueError("Different reference binary: update the version ledger before using it")
    with tempfile.TemporaryDirectory(prefix="ornetic-clients-") as tmp:
        root=pathlib.Path(tmp).resolve()
        with http.server.ThreadingHTTPServer(("127.0.0.1",0),Stub) as stub:
            stub.trace=[]; threading.Thread(target=stub.serve_forever,daemon=True).start()
            try:
                upstream=f"http://127.0.0.1:{stub.server_port}";results={}
                vault=root/"ornetic-vault";vault.mkdir(mode=0o700)
                subprocess.run([ROOT/".build/debug/GatewayLab","seed",vault],check=True)
                def ready(p):
                    row=json.loads((vault/"ready.json").read_bytes());return row["port"] if row["pid"]==p.pid else None
                with service([bindir/"OrneticGateway","--rehearsal",vault,upstream,"0"],root,ready) as port:
                    run_dir=root/"candidate";run_dir.mkdir()
                    for name in EXPECTED:
                        results[name]=cli(name,port,run_dir,stub);print("PASS Swift",name,EXPECTED[name],results[name],flush=True)
                if reference:
                    run_dir=root/"reference";run_dir.mkdir();(run_dir/"accounts").mkdir();port=free_port()
                    config={"config-version":8,"server":{"host":"127.0.0.1","port":port,"server-id":"11546ff8-fe50-442f-90d6-a5f739f1389b"},"management":{"secret-key":"fixture-management","disable-control-panel":True},"access":{"api-keys":["fixture-model"]},"oauth":{"auth-dir":str(run_dir/"accounts")},"api-keys":{}}
                    for name in EXPECTED:
                        config["api-keys"][name]=[{"name":"fixture-"+name,"base-url":upstream,"keys":[{"api-key":"fixture-upstream"}],"models":[{"name":NAMES[name],"alias":NAMES[name],"thinking":{"levels":["xhigh","high","medium","low"]}}]}]
                    conf=run_dir/"config.yaml";conf.write_text(json.dumps(config))
                    binary=run_dir/"reference-core";shutil.copy2(reference,binary)
                    args=[*sandbox([stub.server_port],root,binary,allow_bind=True),binary,"-config",conf]
                    with service(args,run_dir,lambda _:port if answer(port,"/v1/models","fixture-model")[0]==200 else None,env(run_dir)):
                        for name in EXPECTED:
                            observed=cli(name,port,run_dir,stub)
                            if observed!=results[name]:raise RuntimeError(f"Reference mismatch for {name}: {observed!r} vs {results[name]!r}")
                            print("PASS pinned reference differential",name,observed,flush=True)
                        subprocess.run([ROOT/".build/debug/GatewayLab","remote-fixture",str(port)],check=True)
            finally:stub.shutdown()
if __name__=="__main__":
    ap=argparse.ArgumentParser();ap.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");ap.add_argument("--reference",type=pathlib.Path)
    args=ap.parse_args();run(args.bin.resolve(),args.reference)

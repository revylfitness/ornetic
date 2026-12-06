#!/usr/bin/env python3
"""Check the outstanding provider contracts with synthetic credentials and no provider access."""
import argparse, base64, contextlib, hashlib, os, pathlib, shutil, socket, subprocess, tempfile
from client_rehearsal import ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import PIN, KEY, MANAGEMENT, Case, config
import json

GO_PIN="0aaf6d1c3a9eb28979145d13c831637254319c92"
def handshake(port,path,key):
    # The client requests just an ordinary upgrade and closes after the response headers.
    nonce=base64.b64encode(os.urandom(16)).decode()
    with socket.create_connection(("127.0.0.1",port),timeout=2) as s:
        headers=[f"GET {path} HTTP/1.1",f"Host: 127.0.0.1:{port}","Connection: Upgrade","Upgrade: websocket",
                 "Sec-WebSocket-Version: 13","Sec-WebSocket-Key: "+nonce,
                 "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits"]
        if key:headers.append("Authorization: Bearer "+key)
        s.sendall(("\r\n".join(headers)+"\r\n\r\n").encode())
        response=b""
        while b"\r\n\r\n" not in response:
            block=s.recv(2048);assert block and len(response)<16384
            response+=block
        h=response.split(b"\r\n\r\n")[0].lower()
        return int(h.split()[1]), b"sec-websocket-extensions: permessage-deflate" in h

def run(bindir,source,reference):
    assert subprocess.check_output(["git","-C",source,"rev-parse","HEAD"],text=True).strip()==GO_PIN
    assert not subprocess.check_output(["git","-C",source,"status","--porcelain","--","internal/auth/codex","sdk/cliproxy/auth","go.mod","go.sum"])
    with tempfile.TemporaryDirectory(prefix="ornetic-contracts-") as tmp:
        root=pathlib.Path(tmp).resolve();core=root/"reference";shutil.copy2(reference,core)
        assert hashlib.sha256(core.read_bytes()).hexdigest()==PIN
        # Only the build fetches dependencies. Both compiled test binaries run with networking denied.
        for i,(pkg,tests) in enumerate([("./internal/auth/codex",["TestGenerateSIWCAuthURL"]),
                ("./sdk/cliproxy/auth",["TestManagerExecuteStream_AntigravityCreditsFallbackAfterBootstrap429","TestManagerExecuteStream_CodexOnlyDoesNotEnterAntigravityCreditsFallback"])]):
            executable=root/("tests-"+str(i))
            subprocess.run(["go","test","-mod=readonly","-c","-o",executable,pkg],cwd=source,check=True)
            output=subprocess.check_output([*sandbox([],root,executable),executable,"-test.v","-test.run","^("+"|".join(tests)+")$"],cwd=root,env=env(root),stderr=subprocess.STDOUT,text=True)
            assert all("--- PASS: "+name in output for name in tests)
        print("PASS pinned device sign-in identifier and credit fallback/ordinary Codex separation, using fictional executors with networking denied.",flush=True)
        port=free_port();(root/"accounts").mkdir()
        conf=config(Case("websocket","codex",0,1,rounds=0),port)
        conf["oauth"]={"auth-dir":str(root/"accounts"),"providers":{"aistudio":{"ws-auth":True}}}
        conf["upstream"]={"codex":{"websocket-compression":True}}
        cf=root/"config.yaml";cf.write_text(json.dumps(conf))
        with service([*sandbox([],root,core,allow_bind=True),core,"-config",cf],root,lambda _:port if answer(port,"/v1/models",KEY)[0]==200 else None,env(root)):
            reference_ws=[handshake(port,"/v1/ws",None),handshake(port,"/v1/ws",KEY),handshake(port,"/v1/responses",KEY)]
        assert reference_ws[0][0]==401 and reference_ws[1][0]==101 and reference_ws[2]==(101,True),reference_ws
        vault=root/"ornetic-vault";vault.mkdir(mode=0o700);subprocess.run([ROOT/".build/debug/GatewayLab","seed-socket-on",vault],check=True)
        worker=bindir/"OrneticGateway";unused=free_port()
        def ready(p):
            r=json.loads((vault/"ready.json").read_bytes());return r["port"] if r["pid"]==p.pid else None
        with service([*sandbox([],root,worker,allow_bind=True),worker,"--rehearsal",vault,"http://127.0.0.1:"+str(unused),"0"],root,ready,env(root)) as p:
            candidate=[handshake(p,"/v1/ws",None),handshake(p,"/v1/ws","fixture-model"),handshake(p,"/v1/responses","fixture-model")]
        assert candidate[0][0]==401 and candidate[1][0]==403 and candidate[2]==(101,True),candidate
        for name,expected,actual in zip(("AI Studio authentication","AI Studio upgrade","compressed Codex Responses upgrade"),reference_ws,candidate):
            print(("MATCH" if expected==actual else "OPEN"),name,"— Easy:",expected,"Swift:",actual)
if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__);p.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug");p.add_argument("--source",required=True,type=pathlib.Path);p.add_argument("--reference",required=True,type=pathlib.Path);a=p.parse_args();run(a.bin.resolve(),a.source.resolve(),a.reference.resolve())

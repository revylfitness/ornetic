#!/usr/bin/env python3
"""Compare HTTP bodies, downstream encodings, and management reads on disposable v8 listeners."""
from __future__ import annotations
import argparse
import contextlib
import gzip
import hashlib
import http.client
import http.server
import json
import pathlib
import shutil
import subprocess
import tempfile
import threading
import zlib

from client_rehearsal import NAMES, ROOT, answer, env, free_port, sandbox, service
from retry_rehearsal import ACCOUNTS, KEY, MANAGEMENT, PIN, Case, config, imported_fixture

PATH = "/v1/messages"
TEXT = "Wire fixture"
def zstd(data, decode=False, partial=False):
    result = subprocess.run(["zstd", "-qdc" if decode else "-qc"], input=data, capture_output=True)
    if not partial:
        result.check_returncode()
    return result.stdout

def jsonbytes(doc):
    return json.dumps(doc, separators=(",", ":")).encode()

def request_body(size=None, stream=False):
    doc = {"model": NAMES["claude"], "max_tokens": 16, "stream": stream,
           "messages": [{"role": "user", "content": TEXT}]}
    if size is not None:
        doc["messages"][0]["content"] += "a" * (size - len(jsonbytes(doc)))
        assert len(jsonbytes(doc)) == size
    return jsonbytes(doc)

class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        doc = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path.split("?")[0].endswith("/messages")
        content = doc["messages"][0]["content"]
        if isinstance(content, list):
            content = "".join(c["text"] for c in content if c["type"] == "text")
        self.server.seen.append(len(content))
        payload = {"id": "msg_fixture", "type": "message", "role": "assistant", "model": NAMES["claude"],
                   "content": [{"type":"text","text":TEXT}], "stop_reason":"end_turn", "usage":{"input_tokens":1,"output_tokens":2}}
        if doc.get("stream"):
            def event(name, **fields):
                return b"event: " + name.encode() + b"\ndata: " + jsonbytes({"type":name, **fields}) + b"\n\n"
            first = event("message_start", message=dict(payload, content=[], stop_reason=None)) + event("content_block_start", index=0, content_block={"type":"text","text":""}) + event("content_block_delta",index=0,delta={"type":"text_delta","text":TEXT})
            last = event("content_block_stop", index=0) + event("message_delta",delta={"stop_reason":"end_turn"},usage={"output_tokens":2}) + event("message_stop")
            self.send_response(200); self.send_header("Content-Type","text/event-stream"); self.end_headers()
            self.wfile.write(first); self.wfile.flush()
            if self.server.terminal.wait(5):
                self.wfile.write(last)
        else:
            if self.server.reply_size:
                payload["content"][0]["text"] += "x" * (self.server.reply_size - len(jsonbytes(payload)))
            data = jsonbytes(payload)
            self.send_response(200); self.send_header("Content-Type","application/json")
            self.send_header("Content-Length",str(len(data))); self.end_headers(); self.wfile.write(data)

def exercise(port, stub, limit, enabled):
    passed = []
    def hit(name, body, expected=200, *, coding=None, accept=None, key=KEY, chunked=False, n=None,
            encoded=None, stream=False, upgrade=False):
        headers = {"Content-Type":"application/json", "Authorization":"Bearer "+key}
        if coding: headers["Content-Encoding"] = coding
        if accept: headers["Accept-Encoding"] = accept
        if upgrade: headers["Upgrade"] = "websocket"
        with contextlib.closing(http.client.HTTPConnection("127.0.0.1",port,timeout=8)) as c:
            before = len(stub.seen)
            stub.terminal.clear()
            c.request("POST",PATH,[body[:40],body[40:]] if chunked else body,headers,encode_chunked=chunked)
            r = c.getresponse()
            enc = r.getheader("Content-Encoding")
            assert enc == encoded, (name, enc, encoded, r.status)
            vary = "accept-encoding" in [v.strip().lower() for v in (r.getheader("Vary") or "").split(",")]
            assert vary == (enabled and not upgrade and not (limit and not chunked and len(body)>limit)), (name, r.getheaders())
            if stream:
                partial = b""
                while True:
                    part = r.read1(8192)
                    assert part, (name,"no event before completion")
                    partial += part
                    plain = zlib.decompressobj(31).decompress(partial) if enc == "gzip" else zstd(partial,True,True)
                    if b"content_block_delta" in plain: break
                stub.terminal.set()
                wire = partial + r.read()
            else:
                wire = r.read()
            plain = gzip.decompress(wire) if enc == "gzip" else zstd(wire,True) if enc == "zstd" else wire
            assert r.status == expected, (name, r.status, plain[:180])
            if expected == 200:
                assert len(stub.seen) == before+1 and (n is None or stub.seen[-1] == n), (name,stub.seen[-1:])
                if stream: assert b"message_stop" in plain
                else: assert json.loads(plain)["content"][0]["text"].startswith(TEXT)
                kind = None
            else:
                assert len(stub.seen) == before
                error = json.loads(plain)["error"]
                kind = error.get("type") if isinstance(error,dict) else "string"
                if r.status == 413:
                    assert "too large" in str(error)
            passed.append((name,r.status,enc,kind))
            if upgrade:
                # On the same HTTP connection the hint from the first POST must not
                # suppress compression or change dispatch for the next request.
                first_socket = c.sock
                headers.pop("Upgrade")
                c.request("POST", PATH, body, headers)
                again = c.getresponse()
                assert first_socket is not None and c.sock is first_socket and again.status == 200
                assert again.getheader("Content-Encoding") == "gzip"
                assert json.loads(gzip.decompress(again.read()))["content"][0]["text"].startswith(TEXT)
                assert len(stub.seen) == before + 2
    if limit:
        for size in [limit-1,limit,limit+1]:
            hit("plain %d"%size,request_body(size),413 if size>limit else 200)
        for encoder,coding in [(gzip.compress,"gzip"),(zstd,"zstd")]:
            for size in [limit,limit+1]:
                hit(coding+" decoded %d"%size,encoder(request_body(size)),413 if size>limit else 200,coding=coding)
        hit("chunked wire overflow",request_body(limit+1),413,chunked=True)
        hit("oversize declared before auth",request_body(limit+1),413,key="wrong")
        hit("unauthorized body",request_body(),401,key="wrong")
    else:
        with contextlib.closing(http.client.HTTPConnection("127.0.0.1",port,timeout=2)) as slow:
            slow.putrequest("POST",PATH); slow.putheader("Authorization","Bearer wrong"); slow.putheader("Content-Length",str(32<<20)); slow.endheaders()
            denied=slow.getresponse()
            assert denied.status==401 and denied.getheader("Connection")=="close"; denied.read()
            passed.append(("unauthorized slow upload refused at head",401,None,None))
        size = (16<<20)+4096
        hit("zero accepts over 16 MiB",request_body(size),n=size-len(request_body())+len(TEXT))
        for coding,body in [("x-gzip",gzip.compress(request_body())),("ZsTd",zstd(request_body())),
                            ("gzip, zstd",zstd(gzip.compress(request_body()))),("deflate",request_body()),
                            ("gzip",gzip.compress(request_body()[:24])+gzip.compress(request_body()[24:])),
                            ("zstd",zstd(request_body()[:24])+zstd(request_body()[24:]))]:
            hit("request "+coding,body,coding=coding)
        hit("unsupported binary coding",b"fictional bytes",400,coding="br")
        hit("truncated gzip",gzip.compress(request_body())[:-4],400,coding="gzip")
        hit("truncated zstd",zstd(request_body())[:-1],400,coding="zstd")
    if enabled:
        stub.reply_size = 1024
        for accept,coding in [("gzip","gzip"),("gzip, zstd","zstd"),("zstd;q=0.2, gzip;q=0.9","gzip"),
                              ("gzip;q=0,*;q=0.8","zstd"),("gzip;q=oops, br",None),("identity",None),
                              ("*;q=0",None)]:
            hit("negotiate "+accept,request_body(),accept=accept,encoded=coding)
        stub.reply_size = 1023
        hit("below response threshold",request_body(),accept="zstd")
        hit("identity excluded",request_body(),accept="gzip, identity;q=0",encoded="gzip")
        stub.reply_size = 1025
        hit("above response threshold",request_body(),accept="zstd",encoded="zstd")
        hit("skip websocket upgrade",request_body(),accept="gzip",upgrade=True)
        stub.reply_size = 0
        for coding in ("gzip","zstd"):
            hit("incremental "+coding+" SSE",request_body(stream=True),accept=coding,encoded=coding,stream=True)
    else:
        stub.reply_size=1025
        hit("disabled compression",request_body(),accept="gzip, zstd")
        stub.reply_size=0
    return passed

def run(bindir, reference, reference_only):
    with tempfile.TemporaryDirectory(prefix="ornetic-wire-") as tmp, http.server.ThreadingHTTPServer(("127.0.0.1",0),Upstream) as stub:
        root = pathlib.Path(tmp).resolve()
        binary = root/"reference"
        shutil.copy2(reference,binary)
        if hashlib.sha256(binary.read_bytes()).hexdigest()!=PIN: raise ValueError("Wrong 8.1.6 reference")
        stub.seen=[]; stub.terminal=threading.Event(); stub.reply_size=0
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            base = f"http://127.0.0.1:{stub.server_port}"
            for limit,enabled in [(512,True),(0,False)]:
                folder = root/str(limit); folder.mkdir(); (folder/"accounts").mkdir()
                port = free_port()
                conf = config(Case("HTTP","claude",0,1,rounds=0),port)
                conf["server"].update({"max-request-body-bytes":limit,"response-compression":{"enabled":enabled,"min-bytes":1024}})
                keys = {"claude":[{"name":"fixture-claude","base-url":base,"keys":[{"api-key":ACCOUNTS["claude"][0]}],"models":[{"name":NAMES["claude"],"alias":NAMES["claude"]}]}]}
                cfg = folder/"config.yaml"
                cfg.write_text(json.dumps({**conf,"oauth":{"auth-dir":str(folder/"accounts")},"api-keys":keys}))
                with service([*sandbox([stub.server_port],root,binary,allow_bind=True),binary,"-config",cfg],folder,
                             lambda _:port if answer(port,"/v1/models",KEY)[0]==200 else None,env(folder)):
                    expected = exercise(port,stub,limit,enabled)
                print(f"PASS pinned 8.1.6: {len(expected)} cases (limit={limit}, compression={enabled})",flush=True)
                if reference_only: continue
                vault = folder/"ornetic-vault"; imported_fixture(vault,base,conf)
                worker = bindir/"OrneticGateway"
                def ready(p):
                    row=json.loads((vault/"ready.json").read_bytes());return row["port"] if row["pid"]==p.pid else None
                with service([*sandbox([stub.server_port],root,worker,allow_bind=True),worker,"--rehearsal",vault,base,"0"],folder,ready,env(folder)) as candidate:
                    actual = exercise(candidate,stub,limit,enabled)
                    from panel_rehearsal import req
                    route="/v8/management/config"
                    status,blob,h=req(candidate,"GET",route,MANAGEMENT)
                    assert status==200 and json.loads(blob)["server"]["max-request-body-bytes"]==limit
                    original=h["ETag"]
                    for invalid in ({"server":{"response-compression":{"enabled":"false"}}},{"server":{"max-request-body-bytes":-1}},
                                    {"server":{"response-compression":{"min-bytes":True}}}):
                        assert req(candidate,"PATCH",route,MANAGEMENT,json.dumps(invalid),{"If-Match":original})[0]!=200
                        assert req(candidate,"GET",route,MANAGEMENT)[2]["ETag"]==original
                    update={"server":{"max-request-body-bytes":20,"response-compression":{"enabled":not enabled}}}
                    assert req(candidate,"PATCH",route,MANAGEMENT,json.dumps(update),{"If-Match":original})[0]==200
                    assert req(candidate,"POST",PATH,KEY,json.dumps({"prompt":"too long for the new bound"}))[0]==413
                for first,second in zip(expected,actual): assert first==second, (first,second)
                print(f"PASS Swift: {len(actual)} wire comparisons",flush=True)
        finally:
            stub.terminal.set(); stub.shutdown()

if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bin",type=pathlib.Path,default=ROOT/".build/debug")
    p.add_argument("--reference",type=pathlib.Path,required=True)
    p.add_argument("--reference-only",action="store_true")
    a=p.parse_args();run(a.bin.resolve(),a.reference.resolve(),a.reference_only)

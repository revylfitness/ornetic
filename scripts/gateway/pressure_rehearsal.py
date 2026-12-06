#!/usr/bin/env python3
"""Measure cancellation, pre-output failures and peer progress through the real worker."""
import contextlib,http.client,http.server,json,pathlib,select,socket,struct,subprocess,sys,tempfile,threading,time
from client_rehearsal import service
from http_rehearsal import request,api,model,root,lab,configure
bindir=pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/".build/debug"
class Pressure(http.server.BaseHTTPRequestHandler):
    def log_message(self,*_):pass
    def do_POST(self):
        doc=json.loads(self.rfile.read(int(self.headers.get("content-length","0"))));case=doc.get("metadata",{}).get("case","")
        self.server.calls.append(case)
        if case=="refuse":
            self.send_response(403);self.send_header("Content-Length","0");self.end_headers();return
        self.send_response(200);self.send_header("content-type","text/event-stream");self.send_header("transfer-encoding","chunked");self.end_headers()
        def chunk(data):
            self.wfile.write(("%x\r\n"%len(data)).encode()+data+b"\r\n");self.wfile.flush()
        raw='event: content_block_delta\ndata: {"type":"content_block_delta","delta":{"type":"text_delta","text":"'+("x"*2000)+'"}}\n\n'
        try:
            if case=="stalled":
                self.server.opened.set();self.connection.settimeout(2)
                while not self.server.stop.is_set():
                    # Track downstream pressure by observing how much the upstream can actually push.
                    chunk(raw.encode()*8);self.server.sent+=len(raw)*8
            elif case=="cancel-before-token":
                self.server.opened.set()
                for i in range(400):chunk(b": keepalive\n\n");time.sleep(.025)
            elif case=="finish-without-eof":
                chunk(b'event: message_stop\ndata: {"type":"message_stop"}\n\n');self.server.stop.wait(5)
            else:
                chunk(raw.encode());chunk(b'event: message_stop\ndata: {"type":"message_stop"}\n\n');self.wfile.write(b"0\r\n\r\n");self.wfile.flush()
        except (OSError,TimeoutError):pass
        finally:
            if case in ("cancel-before-token","stalled"):self.server.closed.set()
    def do_GET(self):
        data=b'{"five_hour":{"utilization":14,"resets_at":null}}';self.send_response(200);self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
def run():
    with tempfile.TemporaryDirectory(prefix="ornetic-pressure-") as tmp, http.server.ThreadingHTTPServer(("127.0.0.1",0),Pressure) as stub:
        stub.daemon_threads=True;stub.opened=threading.Event();stub.closed=threading.Event();stub.stop=threading.Event();stub.calls=[];stub.sent=0
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        try:
            folder=pathlib.Path(tmp);subprocess.run([lab,"seed",folder],check=True)
            def ready(p):
                j=json.loads((folder/"ready.json").read_bytes());return j["port"] if j["pid"]==p.pid else None
            with service([bindir/"OrneticGateway","--rehearsal",folder,"http://127.0.0.1:"+str(stub.server_port),"0"],folder,ready) as port:
                configure(port,{"routing":{"cooldown":{"disable-cooling":True},"retry":{"request-retry":3}}})
                def body(case):return {"model":"opus","stream":True,"messages":[],"max_tokens":10,"metadata":{"case":case}}
                for case in ["cancel-before-token","stalled"]:
                    stub.opened.clear();stub.closed.clear()
                    slow=socket.socket();slow.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,1024);slow.settimeout(4);slow.connect(("127.0.0.1",port))
                    payload=json.dumps(body(case)).encode()
                    slow.sendall(b"POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer fixture-model\r\nContent-Length: "+str(len(payload)).encode()+b"\r\n\r\n"+payload)
                    try:
                        assert stub.opened.wait(3)
                        if case=="stalled":
                            time.sleep(.3)
                            assert request(port,"/v1/messages",model,body("peer"))[0]==200
                            assert api(port,"c1","https://api.anthropic.com/api/oauth/usage")[1]["status_code"]==200
                            assert stub.sent < 32*1024*1024, "unbounded stalled stream"
                    finally:
                        slow.setsockopt(socket.SOL_SOCKET,socket.SO_LINGER,struct.pack("ii",1,0));slow.close()
                    assert stub.closed.wait(4),case+": upstream not cancelled"
                    assert stub.calls.count(case)==1
                    print("PASS",case,"upstream closed; no replay",flush=True)
                assert request(port,"/v1/messages",model,body("refuse"))[0]==403 and stub.calls.count("refuse")==1
                t=time.monotonic();assert b"message_stop" in request(port,"/v1/messages",model,body("finish-without-eof"))[1];assert time.monotonic()-t<2
                print("PASS refusal preserved; delivered terminal event does not wait for upstream EOF")
        finally:stub.stop.set();stub.shutdown()
if __name__=="__main__":run()

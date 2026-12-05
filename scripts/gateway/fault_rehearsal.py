#!/usr/bin/env python3
"""Hard-stop the driver at physical boundaries; independent Swift watchdog must verify the recovered listener."""
import contextlib,fcntl,http.server,json,os,pathlib,signal,socket,subprocess,sys,tempfile,threading,time
from client_rehearsal import free_port
from http_rehearsal import Upstream,root,lab,request,mg
bindir=pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/".build/debug"
worker=bindir/"OrneticGateway"
def waitfor(fn,timeout):
    end=time.monotonic()+timeout
    while time.monotonic()<end:
        try:
            val=fn()
            if val:return val
        except (OSError,ValueError,ConnectionError):pass
        time.sleep(.05)
    raise TimeoutError("recovery condition not met")
def run():
    with http.server.ThreadingHTTPServer(("127.0.0.1",0),Upstream) as stub:
        threading.Thread(target=stub.serve_forever,daemon=True).start();fixture="http://127.0.0.1:"+str(stub.server_port)
        try:
            for point in ["armed","quit-before-ack","fenced","copied","bind-before-start","bound","foreign","restoring"]:
                with tempfile.TemporaryDirectory(prefix="ornetic-fault-") as tmp:
                    v=pathlib.Path(tmp);old=v/"ornetic-original";port=free_port();processes=[];stranger=None
                    def proc(args):p=subprocess.Popen(args,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);processes.append(p);return p
                    def ctl(cmd):return subprocess.check_output([lab,cmd,v],text=True).strip()
                    try:
                        ctl("seed");subprocess.run([lab,"seed",old],check=True)
                        orig=proc([worker,"--rehearsal",old,fixture,str(port)])
                        def who():return request(port,"/v8/management/server/server-id",mg)[1]["server-id"]
                        originalID=waitfor(who,4)
                        # Only this process holds the driver lease. SIGKILL must cause OS-level release.
                        driver=proc([sys.executable,"-c","import fcntl,sys,time;f=open(sys.argv[1],'a');fcntl.flock(f,fcntl.LOCK_EX);open(sys.argv[2],'w').close();time.sleep(120)",v/"driver.lock",v/"driver-ready"])
                        waitfor(lambda:(v/"driver-ready").exists(),3)
                        watch=proc([lab,"watch-fixture",v,fixture,worker, str(port)])
                        waitfor(lambda:(v/"watchdog-ready.json").exists(),3)
                        ctl("arm")
                        if point!="armed":
                            ctl("mutation");orig.terminate();orig.wait(3)
                            if point!="quit-before-ack":
                                ctl("fenced")
                                if point!="fenced":
                                    ctl("copied")
                                    if point!="copied":
                                        ctl("testing")
                                        if point in ["bound","restoring"]:
                                            begin=time.monotonic();candidate=proc([worker,"--rehearsal",v,fixture,str(port)])
                                            # Read the worker handshake; an unreserved management probe must abort a trial.
                                            def bound():
                                                row=json.loads((v/"ready.json").read_bytes())
                                                return row["pid"]==candidate.pid and row["port"]==port and row["instance"]!=originalID
                                            assert waitfor(bound,15)
                                            if point=="restoring":ctl("restoring")
                                        elif point=="foreign":
                                            stranger=socket.socket();stranger.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);stranger.bind(("127.0.0.1",port));stranger.listen()
                        start=time.monotonic();driver.kill();driver.wait(2)
                        if stranger:
                            waitfor(lambda:ctl("journal")=="restoring",4);assert watch.poll() is None
                            stranger.close();stranger=None
                        assert watch.wait(58)==0 and ctl("journal")=="restored" and who()==originalID
                        print("PASS independent restore at",point,"in %.2fs"%(time.monotonic()-start),flush=True)
                    finally:
                        if stranger:stranger.close()
                        for p in processes:
                            if p.poll() is None:p.terminate()
                        for p in processes:
                            with contextlib.suppress(subprocess.TimeoutExpired):p.wait(2)
                        # The rescue may have launched the replacement outside the controller's process group.
                        try:
                            row=json.loads((old/"ready.json").read_bytes())
                            if row["pid"]!=orig.pid and row["instance"]==originalID:os.kill(row["pid"],signal.SIGTERM)
                        except (OSError,ValueError,UnboundLocalError):pass
        finally:stub.shutdown()
if __name__=="__main__":run()

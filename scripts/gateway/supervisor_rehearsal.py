#!/usr/bin/env python3
"""Exercise the actual bundled controller and child without touching launchd, Keychain, or installed apps."""
import contextlib, json, os, pathlib, select, signal, subprocess, sys, tempfile, time, threading, http.server
from http_rehearsal import Upstream, request, calls
ROOT=pathlib.Path(__file__).resolve().parents[2]
BIN=pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else ROOT/".build/debug"
def run():
    with http.server.ThreadingHTTPServer(("127.0.0.1",0),Upstream) as stub, tempfile.TemporaryDirectory(prefix="ornetic-lifecycle-") as temp:
        threading.Thread(target=stub.serve_forever,daemon=True).start()
        directory=pathlib.Path(temp);url="http://127.0.0.1:"+str(stub.server_port)
        subprocess.run([ROOT/".build/debug/GatewayLab","seed",directory],check=True)
        def start(session):
            return subprocess.Popen([BIN/"OrneticGatewaySupervisor","--rehearsal-control",directory,url,session],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        def call(verb,fields=None,revision=None):
            proc.stdin.write(json.dumps(dict(verb=verb,fields=fields or {},revision=revision)).encode()+b"\n");proc.stdin.flush()
            assert select.select([proc.stdout],[],[],22)[0],"control timeout"
            data=json.loads(proc.stdout.readline());assert not data.get("error"),(verb,data.get("error"));return data
        def wait(check):
            end=time.monotonic()+10
            while time.monotonic()<end:
                s=call("status")["snapshot"]
                if check(s):return s
                time.sleep(.1)
            raise AssertionError("condition not reached; state: "+s["state"])
        def ready():return json.loads((directory/"ready.json").read_bytes())
        proc=start("first")
        try:
            call("start");running=wait(lambda s:s["state"]=="Running")
            assert request(running["runningPort"],"/v1/models","fixture-model")[0]==200
            local = directory / ".t3" / "userdata"
            local.mkdir(parents=True)
            settings = local / "settings.json"
            initial = {"favorites": [{"provider": "claudeAgent", "model": "claude-opus-5-5"}],
                       "defaultModelSelection": {"instanceId": "claudeAgent", "model": "claude-opus-5-5"}}
            settings.write_text(json.dumps(initial))
            (local / "model-manifest.json").write_text(json.dumps({"manifest": {"currentModels": {
                "claudeAgent": ["claude-opus-5-6", "claude-sonnet-5-6"], "codex": ["gpt-6.1-sol"]}}}))
            launch = call("refreshModels", {"onLaunch": "true"})["snapshot"]
            assert not launch["autoUpdateT3Favorites"] and json.loads(settings.read_text()) == initial
            assert launch["catalogCounts"] == {"claude": 2, "codex": 1}
            assert "claude-opus-5-6" in launch["claudeModels"]
            assert call("refreshModels", {"onLaunch": "true"})["snapshot"]["revision"] == launch["revision"]
            stub.catalog_outage = True
            partial = call("refreshModels", {"syncCodex": "false"})
            assert partial["refreshedModels"] == {"codex": ["gpt-6.1-sol"]}
            assert partial["snapshot"]["claudeModels"] == launch["claudeModels"]
            call("configure", {"autoUpdateT3Favorites": "true"}, partial["snapshot"]["revision"])
            checked = wait(lambda s: "t3FavoritesCheckedAt" in s)
            assert "Skipped Claude" in checked["t3FavoritesStatus"] and json.loads(settings.read_text()) == initial
            stub.catalog_outage = False
            print("PASS launch catalog, duplicate suppression and partial outage retaining cached models")
            old=ready();proc.kill();proc.wait(5)
            proc=start("first");wait(lambda s:s["state"]=="Running" and s.get("generation")!=old["generation"])
            check = call("refreshModels", {"onLaunch": "true"})["snapshot"]
            assert check["autoUpdateT3Favorites"] and "Added 1" in check["t3FavoritesStatus"]
            assert json.loads(settings.read_text()) == dict(initial, favorites=[{"provider": "claudeAgent", "model": "claude-opus-5-6"}])
            backups = directory / "Library/Application Support/ProfileDeck/Model Backups"
            copies = list(backups.glob("t3-*.json"))
            assert len(copies) == 1 and json.loads(copies[0].read_text()) == initial
            call("configure", {"autoUpdateT3Favorites": "false"}, check["revision"])
            settings.write_text(json.dumps(initial))
            disabled = call("refreshModels", {"syncCodex": "false"})["snapshot"]
            assert not disabled["autoUpdateT3Favorites"] and json.loads(settings.read_text()) == initial
            print("PASS opt-in favorites, failed provider isolation, restart upgrade, backup and opt-out")
            # A killed supervisor loses the private pipe, so its former child cannot become an orphaned second owner.
            for i in range(3):
                old=ready();os.kill(old["pid"],signal.SIGKILL)
                if i<2:wait(lambda s:s["state"]=="Running" and s.get("generation")!=old["generation"])
                else:wait(lambda s:"three times" in s["state"])
            call("start");s=wait(lambda s:s["state"]=="Running")
            call("configure",{"atLogin":"true"},s["revision"]);call("stop");wait(lambda s:s["state"]=="Stopped")
            proc.kill();proc.wait(5);proc=start("first");assert call("status")["snapshot"]["state"]=="Stopped"
            proc.kill();proc.wait(5);proc=start("second");s=wait(lambda s:s["state"]=="Running")
            call("configure",{"atLogin":"false"},s["revision"]);s=call("status")["snapshot"];assert s["state"]=="Running"
            old=ready();proc.kill();proc.wait(5);proc=start("third");assert call("status")["snapshot"]["state"]=="Stopped"
            # Browser exchange and renewal use this temporary stub; authentication never leaves loopback.
            s=call("status")["snapshot"]
            from urllib.parse import urlsplit,parse_qs
            challenge=call("beginSignIn",dict(provider="codex",name="Disposable",clientID="fixture-registered",models="gpt-6.1-sol"),s["revision"])
            q=parse_qs(urlsplit(challenge["value"]).query); redirect=q["redirect_uri"][0]+"?code=fictional&state="+q["state"][0]
            s=call("finishSignIn",{"callback":redirect})["snapshot"];a=next(x for x in s["accounts"] if x["name"]=="Disposable")
            assert a["id"] in s["renewable"]
            s=call("renewAccount",{"id":a["id"]},s["revision"])["snapshot"]
            s=call("enableAccount",{"id":a["id"],"enabled":"false"},s["revision"])["snapshot"];assert not next(x for x in s["accounts"] if x["id"]==a["id"])["enabled"]
            s=call("enableAccount",{"id":a["id"],"enabled":"true"},s["revision"])["snapshot"]
            s=call("removeAccount",{"id":a["id"]},s["revision"])["snapshot"];assert len(s["accounts"])==6
            assert sum(x[0].endswith("/oauth/token") for x in calls)==2
            print("PASS packaged supervisor protocol: parent death, worker death, rapid-crash stop, explicit stop, session epoch and login preference")
            print("PASS browser callback, single token exchange and rotation, disable/enable and account removal with fictional providers")
        finally:
            if proc.poll() is None:proc.terminate();proc.wait(6)
            stub.shutdown()
if __name__=="__main__":run()

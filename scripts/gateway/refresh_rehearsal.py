#!/usr/bin/env python3
"""Exercise refresh, restart and model failover with a local issuer and throwaway vault."""
import http.server
import json
import pathlib
import select
import socket
import subprocess
import tempfile
import threading
import time
import urllib.parse

from http_rehearsal import Upstream, bindir, calls, lab, model, request


class Issuer(Upstream):
    def do_POST(self):
        if not self.path.endswith("/oauth/token"):
            return super().do_POST()
        obj = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if obj["grant_type"] == "authorization_code":
            token = obj["code"]
            lifetime = 1
            status = 200
        else:
            token = obj["refresh_token"]
            self.server.exchanges.append(token)
            lifetime = 3600
            status = self.server.reply
            if status == "drop":
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                return
        payload = {"access_token": token + "-access", "refresh_token": token, "expires_in": lifetime}
        if status != 200:
            payload = {"error": "private-provider-detail"}
        if status == 202:
            # Simulate a successful response whose replacement token cannot be parsed.
            status, payload = 200, {}
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        if status == 429:
            self.send_header("Retry-After", "31")
        self.end_headers()
        self.wfile.write(body)


def run():
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Issuer) as server, \
            tempfile.TemporaryDirectory(prefix="ornetic-refresh-") as temp:
        server.exchanges = []
        server.reply = 429
        threading.Thread(target=server.serve_forever, daemon=True).start()
        directory = pathlib.Path(temp)
        url = f"http://127.0.0.1:{server.server_port}"
        subprocess.run([lab, "seed", directory], check=True)

        def launch(target=url):
            return subprocess.Popen([bindir / "OrneticGatewaySupervisor", "--rehearsal-control",
                                     directory, target, "fixture"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

        def control(verb="status", **fields):
            rev = control()["revision"] if verb != "status" else None
            proc.stdin.write(json.dumps(dict(verb=verb, fields=fields, revision=rev)).encode() + b"\n")
            proc.stdin.flush()
            assert select.select([proc.stdout], [], [], 25)[0]
            reply = json.loads(proc.stdout.readline())
            assert not reply.get("error"), reply.get("error")
            if verb == "beginSignIn":
                return urllib.parse.parse_qs(urllib.parse.urlsplit(reply["value"]).query)
            return reply["snapshot"]

        def login(token):
            q = control("beginSignIn", provider="claude", replace="c1.json")
            redirect = q["redirect_uri"][0] + "?code=" + token + "&state=" + q["state"][0]
            snapshot = control("finishSignIn", callback=redirect)
            assert "c1.json" not in snapshot["refreshFailures"]
            assert "c1.json" in snapshot["renewable"]
            time.sleep(1.1)

        def wait(check, seconds=8):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                state = control()
                if check(state):
                    return state
                time.sleep(.2)
            raise AssertionError("refresh condition timed out")

        def send():
            port = wait(lambda s: s["state"] == "Running")["runningPort"]
            return request(port, "/v1/messages", model, {"model": "opus", "messages": [], "max_tokens": 5})

        proc = launch()
        try:
            control("configure", policy="firstAvailable")
            control("start")
            login("test-rate-limit")
            assert send()[0] == 200 and calls[-1][1] == "Bearer fixture-c2"
            state = control()
            issue = state["refreshFailures"]["c1.json"]
            assert issue["reason"] == "rateLimited" and issue["retryAt"] - issue["at"] >= 31
            assert "c1.json" not in state["needsSignIn"]
            assert "private-provider-detail" not in json.dumps(state)
            control("stop")
            wait(lambda s: s["state"] == "Stopped")
            proc.terminate()
            proc.wait(6)
            proc = launch()
            server.reply = 200
            control("start")
            assert send()[0] == 200 and calls[-1][1] == "Bearer fixture-c2"
            assert server.exchanges == ["test-rate-limit"]
            wait(lambda s: "c1.json" not in s["refreshFailures"] and "c1.json" not in s["refreshing"], 55)
            assert server.exchanges == ["test-rate-limit"] * 2
            assert send()[0] == 200 and calls[-1][1] == "Bearer test-rate-limit-access"
            print("PASS safe backoff, failover, restart, automatic retry and return to service", flush=True)
            for reply, reason in [(401, "rejected"), (202, "uncertain"), (503, "uncertain"), ("drop", "uncertain")]:
                login("test-" + str(reply))
                server.reply = reply
                before = len(server.exchanges)
                for _ in range(2):
                    assert send()[0] == 200 and calls[-1][1] == "Bearer fixture-c2"
                state = control()
                assert "c1.json" in state["needsSignIn"]
                assert state["refreshFailures"]["c1.json"]["reason"] == reason
                assert len(server.exchanges) == before + 1
            print("PASS rejected, malformed and lost responses stay fenced until sign-in", flush=True)
            control("stop")
            login("test-connect")
            proc.terminate()
            proc.wait(6)
            # Reserve a local port without listening. No request can reach an issuer.
            with socket.socket() as offline:
                offline.bind(("127.0.0.1", 0))
                proc = launch(f"http://127.0.0.1:{offline.getsockname()[1]}")
                state = control("fetchQuotas")
                assert state["refreshFailures"]["c1.json"]["reason"] == "connection"
                assert "c1.json" in state["renewable"]
                assert "c1.json" not in state["needsSignIn"]
            print("PASS connection refusal schedules retry without losing the credential", flush=True)
        finally:
            proc.terminate()
            proc.wait(6)
            server.shutdown()


if __name__ == "__main__":
    run()

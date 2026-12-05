#!/usr/bin/env python3
"""Run the pinned T3 usage reader and both installed clients through ONE provisional fixture worker."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from client_rehearsal import NAMES, ROOT, Stub, cli, service
from http_rehearsal import Upstream


class PilotProvider(Upstream):
    def do_GET(self):
        if not self.path.endswith("/oauth/usage"):
            return super().do_GET()
        values = {"Bearer fixture-c1": 12, "Bearer fixture-c2": 24, "Bearer fixture-c3": 36}
        account = self.headers.get("Authorization")
        if account not in values:
            return self.send_error(401)
        body = json.dumps({"five_hour": {"utilization": values[account], "resets_at": None}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path.split("?")[0].endswith(("/messages", "/responses")):
            return Stub.do_POST(self)
        super().do_POST()


def run(helpers, checkout):
    if subprocess.check_output(["git", "-C", checkout, "rev-parse", "HEAD"], text=True).strip() != "ca81b7b97a1c4b91e5ac25768d0f6629f37732fd":
        raise ValueError("Unverified T3 version")
    app = checkout / "apps/server"
    lab = ROOT / ".build/debug/GatewayLab"
    with tempfile.TemporaryDirectory(prefix="ornetic-pilot-") as tmp:
        root = Path(tmp).resolve()
        def ctl(verb):
            return subprocess.check_output([lab, verb, root], text=True).strip()
        ctl("seed")
        marker = ctl("trial")
        with http.server.ThreadingHTTPServer(("127.0.0.1", 0), PilotProvider) as provider:
            provider.trace = []
            threading.Thread(target=provider.serve_forever, daemon=True).start()
            try:
                def ready(proc):
                    row = json.loads((root / "ready.json").read_bytes())
                    return row if row["pid"] == proc.pid else None
                with service([helpers / "OrneticGateway", "--rehearsal", root, "http://127.0.0.1:"+str(provider.server_port),"0"], root, ready) as worker:
                    port = worker["port"]
                    assert port > 1023 and port != 8317
                    ctl("dispatch-limits")
                    with tempfile.NamedTemporaryFile(prefix="ornetic-pilot-", suffix=".test.ts", dir=app/"src/usage") as f:
                        f.write((ROOT/"scripts/gateway/t3-pilot.test.ts").read_bytes()); f.flush()
                        subprocess.run([app/"node_modules/.bin/vp", "test", "run", f.name], check=True, cwd=app,
                                       env=dict(os.environ, ORNETIC_TEST_PORT=str(port)), timeout=40)
                    ctl("confirm-limits")
                    for name in ("codex", "claude"):
                        ctl("dispatch-"+name)
                        route = "responses" if name == "codex" else "messages"
                        effort = "xhigh" if name == "codex" else None
                        actual = cli(name, port, root, provider, prompt=marker+". Reply with fixture confirmation. Use no tools.")
                        if actual != [(route, NAMES[name], effort)]: raise AssertionError("Unexpected model turn or retry")
                        # A client's terminal result can arrive just ahead of the durable worker receipt.
                        # Only poll local evidence; never dispatch or send a second request.
                        deadline = time.monotonic()+4
                        while not (row := json.loads(ctl("model-receipts")).get(name)) and time.monotonic()<deadline:
                            time.sleep(.03)
                        assert row and row["generation"] == worker["generation"] and row["model"] == NAMES[name]
                        assert row["operation"] == "/v1/"+route and row.get("effort") == effort
                        assert row["accountIndex"] in (["idx-o1"] if name=="codex" else ["idx-c1","idx-c2","idx-c3"])
                        ctl("confirm-"+name)
                    ctl("commit")
                    assert ctl("journal") == "committed"
            finally:
                provider.shutdown()
    print("PASS one fictional generation: pinned T3 reads four fresh quotas; installed Codex and Claude each finish once, matched to model, protocol and account")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())

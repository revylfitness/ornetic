#!/usr/bin/env python3
"""Exercise the signed ZIP from fresh and migrated fictional stores with Easy inaccessible."""
import argparse
import contextlib
import datetime as dt
import http.client
import http.server
import json
import os
from pathlib import Path
import platform
import select
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from build_manifest import digest, input_digest, source_digest
from client_rehearsal import env, free_port, sandbox
from http_rehearsal import Upstream, calls, request
from install_bundle import verify_new

ROOT = Path(__file__).resolve().parents[2]
DOC = ROOT / "docs/local-api"
MODELS = {"claude": "claude-opus-5-5", "codex": "gpt-6.1-sol"}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class Issuer(Upstream):
    """A first access token expires immediately. Only the rotated token will work."""
    def do_POST(self):
        if not self.path.endswith("/oauth/token"):
            return super().do_POST()
        provider = {"/platform.claude.com/v1/oauth/token": "claude", "/auth.openai.com/oauth/token": "codex"}.get(self.path)
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        fields = (json.loads(raw) if provider == "claude"
                  else {k: v[0] for k, v in parse_qs(raw.decode()).items()})
        kind = fields.get("grant_type")
        if (not provider or kind not in ("authorization_code", "refresh_token")
                or fields.get("client_id") != "fixture-" + provider
                or fields.get("code" if kind == "authorization_code" else "refresh_token")
                != ("code-" if kind == "authorization_code" else "refresh-") + provider
                or (provider, kind) in self.server.exchanges):
            return self.send_error(400)
        self.server.exchanges.append((provider, kind))
        rotated = kind == "refresh_token"
        data = json.dumps({"access_token": ("rotated-" if rotated else "first-") + provider,
                           "refresh_token": ("next-" if rotated else "refresh-") + provider,
                           "expires_in": 3600 if rotated else 1, "token_type": "Bearer"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_fake(self):
        provider = {"/api.anthropic.com/v1/messages": "claude",
                    "/chatgpt.com/backend-api/codex/responses": "codex",
                    "/api.anthropic.com/api/oauth/usage": "claude",
                    "/chatgpt.com/backend-api/wham/usage": "codex"}.get(self.path)
        accepted = ({"codex":"fixture-access-1", "claude":"fictional-claude"} if self.server.imported
                    else {name:"rotated-"+name for name in MODELS})
        if not provider or self.headers.get("Authorization") != "Bearer " + accepted[provider]:
            return self.send_error(403)
        super().handle_fake()


def confinement(helpers, folder, stub_port, worker_port):
    prefix = sandbox([stub_port], folder)
    home = Path.home()
    excluded = [Path("/Applications/EasyCLIProxyAPI.app"), home/"Applications/EasyCLIProxyAPI.app",
                home/"Library/Application Support/com.cpa.gui", home/"Library/Application Support/ProfileDeck",
                home/".cli-proxy-api", folder/"ornetic-imported/stage", folder/"Easy-canary"]
    q = lambda path: json.dumps(str(path))
    prefix[-1] += ('\n(deny file-read* file-write* ' + ' '.join('(subpath '+q(p)+')' for p in excluded) + ')'
                   +'\n(deny process-exec)\n(allow process-exec ' +
                   ' '.join('(literal '+q(p)+')' for p in (helpers/"OrneticGatewaySupervisor", helpers/"OrneticGateway", "/usr/sbin/lsof")) + ')'
                   +'\n(allow network-bind (local ip "localhost:%d"))' % worker_port)
    # Check both sides of the file barrier on harmless sentinels (never probe a real credential).
    for name, readable in (("Easy-canary", False), ("Ornetic-canary", True)):
        sentinel = folder/name
        sentinel.write_text("test")
        probe = subprocess.run([*prefix[:-1], prefix[-1]+'\n(allow process-exec (literal "/bin/cat"))',
                                "/bin/cat", sentinel], capture_output=True, timeout=5)
        require((probe.returncode == 0 and probe.stdout == b"test") if readable else probe.returncode != 0,
                "File barrier did not distinguish the two sentinels")
    return prefix


@contextlib.contextmanager
def supervisor(prefix, helpers, vault, url, environment):
    proc = subprocess.Popen([*prefix, helpers/"OrneticGatewaySupervisor", "--rehearsal-control", vault, url, "fixture"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            env=environment, cwd=vault, text=True)
    def call(verb, fields=None, revision=None):
        proc.stdin.write(json.dumps({"verb": verb, "fields": fields or {}, "revision": revision})+"\n")
        proc.stdin.flush()
        require(select.select([proc.stdout], [], [], 10)[0], "Timed out: "+verb)
        line = proc.stdout.readline()
        require(bool(line), "Supervisor exited: "+verb)
        reply = json.loads(line)
        require("error" not in reply and "snapshot" in reply, "Supervisor refused: "+verb)
        return reply
    try:
        yield call
    finally:
        proc.stdin.close()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill(); proc.wait(3)
        proc.stdout.close()


def running(call, port):
    call("start")
    until = time.monotonic()+10
    while time.monotonic() < until:
        s = call("status")["snapshot"]
        if s["state"] == "Running" and s.get("runningPort") == port and s.get("generation"):
            return s
        time.sleep(.08)
    raise RuntimeError("Could not verify the signed worker on the spare port")


def exercise(app, folder, imported):
    helpers = app/"Contents/Library/Helpers"
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Issuer) as stub:
        port = free_port()
        require(port > 1023 and stub.server_port > 1023 and 8317 not in (stub.server_port, port), "Unsafe fixture port")
        if imported:
            # This test actually previews, stages and activates synthetic v8 files. Its
            # journal confirmations simulate a completed handoff; this is not a cutover test.
            build_env = {k:v for k,v in os.environ.items() if not k.startswith("ORNETIC_")}
            subprocess.run(["swift", "test", "-j", "8", "--disable-automatic-resolution", "--filter",
                            "testRestoreExportsConfirmedRotationAndPreservesUnrelatedBytesAndACLMode"],
                           cwd=ROOT, env=dict(build_env, ORNETIC_STANDALONE_FIXTURE=str(folder),
                                              ORNETIC_STANDALONE_PORT=str(port)), timeout=150, check=True,
                           stdout=sys.stderr)
            v = folder/"ornetic-imported"
            require({p.name for p in v.iterdir()} == {"state.sealed", "handoff.sealed", "fixture.key"},
                    "The cold copy must contain only Ornetic state and its test-only vault key")
            mg, client = "private-management", "private-model"  # Known only from the fictional source.
            models = {"codex":"test", "claude":"c-test"}
        else:
            v = folder/"ornetic-vault"; v.mkdir(mode=0o700)
            models = MODELS
        prefix = confinement(helpers, folder, stub.server_port, port)
        args = prefix, helpers, v, f"http://127.0.0.1:{stub.server_port}", env(folder)
        stub.exchanges = []
        stub.imported = imported
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        try:
            if imported:
                # Negative control against the stub alone: the pre-rotation token cannot serve.
                with contextlib.closing(http.client.HTTPConnection("127.0.0.1", stub.server_port, timeout=3)) as peer:
                    peer.request("GET", "/chatgpt.com/backend-api/wham/usage",
                                 headers={"Authorization":"Bearer fixture-access-0"})
                    require(peer.getresponse().status == 403, "Fixture issuer still accepts the superseded grant")
            previous = identity = None
            for cold_start in range(2):
                with supervisor(*args) as call:
                    if cold_start == 0 and not imported:
                        require(not call("status")["snapshot"]["configured"], "Store was not empty")
                        s = call("setup")["snapshot"]
                        s = call("configure", {"port": str(port)}, s["revision"])["snapshot"]
                        mg = call("revealKey", {"id": "management"})["value"]
                        issued = call("issueKey", {"name": "Local clients"}, s["revision"])
                        client, s = issued["value"], issued["snapshot"]
                        require(mg and client and mg != client, "Expected distinct credentials")
                        for provider, model in MODELS.items():
                            challenge = call("beginSignIn", {"provider": provider, "clientID": "fixture-"+provider,
                                             "name": provider, "models": model}, s["revision"])
                            query = parse_qs(urlsplit(challenge["value"]).query)
                            callback = query["redirect_uri"][0]+"?code=code-"+provider+"&state="+query["state"][0]
                            s = call("finishSignIn", {"callback": callback})["snapshot"]
                        call("setAlias", {"name": "opus", "model": MODELS["claude"]}, s["revision"])
                    s = running(call, port)
                    require(s["generation"] != previous, "Old worker answered after restart")
                    previous = s["generation"]
                    status, ids = request(port, "/v0/management/auth-files", mg)
                    require(status == 200, "Management key refused")
                    accounts = {a["provider"]: (a["id"], a["auth_index"]) for a in ids["files"]}
                    require(set(accounts) == set(MODELS) and len(ids["files"]) == 2, "Wrong account pool")
                    if imported:
                        require(accounts == {"claude":("claude","idx-c"), "codex":("public","idx")},
                                "Cold copy lost the original public account IDs or indices")
                    rc, sid = request(port, "/v8/management/server/server-id", mg)
                    require(rc == 200 and sid.get("server-id"), "No server identity")
                    if imported:
                        require(sid["server-id"] == "9ce296c3-cfca-4dea-89f3-d641afb884b1", "Lost the source server ID")
                    now = sid["server-id"], accounts
                    require(identity is None or now == identity, "Cold restart changed server or account identity")
                    identity = now
                    require(request(port, "/v0/management/auth-files", client)[0] == 401 and
                            request(port, "/v1/models", mg)[0] == 401, "Key scopes changed")
                    for name, target in (("claude", "https://api.anthropic.com/api/oauth/usage"),
                                         ("codex", "https://chatgpt.com/backend-api/wham/usage")):
                        status, result = request(port, "/v0/management/api-call", mg,
                                                 {"auth_index": accounts[name][1], "method": "GET", "url": target})
                        require(status == 200 and result.get("status_code") == 200, "Quota read failed: "+name)
                    status, msg = request(port, "/v1/messages", client,
                                          {"model": models["claude"] if imported else "opus", "max_tokens": 8,
                                           "messages": [{"role":"user","content":"fictional"}]})
                    require(status == 200 and msg.get("stop_reason") == "end_turn" and msg.get("model") == models["claude"],
                            "Claude route did not complete")
                    status, resp = request(port, "/v1/responses", client,
                                           {"model": models["codex"], "input": "fictional", "reasoning": {"effort":"xhigh"}})
                    require(status == 200 and resp.get("status") == "completed" and resp.get("model") == models["codex"]
                            and calls[-1][2].get("reasoning",{}).get("effort") == "xhigh", "Codex route did not complete")
                    call("stop")
            expected = [] if imported else sorted((p, k) for p in MODELS for k in ("authorization_code","refresh_token"))
            require(sorted(stub.exchanges) == expected,
                    "Missing, repeated or unexpected provider exchange")
        finally:
            stub.shutdown()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="ZIP made from this source checkout")
    parser.add_argument("--sha256", required=True, help="Expected SHA-256 from the release checksums")
    parser.add_argument("--record", action="store_true", help="Record the successful result under build/")
    args = parser.parse_args()
    archive = args.archive.resolve(strict=True)
    sha = digest(archive)
    require(sha == args.sha256.lower(), "Archive differs from the expected release checksum")
    with tempfile.TemporaryDirectory(prefix="ornetic-standalone-") as tmp:
        folder = Path(tmp).resolve()
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, folder], check=True)
        app = folder/"Ornetic.app"
        verify_new(app)
        manifest = json.loads((app/"Contents/Resources/GatewayBuild.json").read_bytes())
        require(manifest["source_sha256"] == source_digest(), "The fixture builder and signed app are from different sources")
        for imported in (False, True):
            exercise(app, folder, imported)
    inputs = [Path(__file__).resolve().with_name(n) for n in
              ("standalone_rehearsal.py", "client_rehearsal.py", "http_rehearsal.py", "build_manifest.py", "install_bundle.py")]
    inputs.append(ROOT/"Tests/GatewayTests/GatewayMigrationTests.swift")
    result = {"at": dt.datetime.now(dt.timezone.utc).isoformat(), "macOS": platform.mac_ver()[0], "arch": platform.machine(),
              "archive_sha256": sha, "verification_sha256": input_digest(inputs), "result": "passed",
              "scope": "Fresh and migrated fictional stores; signed supervisor and worker from the ZIP; Easy inaccessible; local issuer only.",
              "observed": ["Two independent supervisor and worker starts per store; same address, server and account IDs, and keys.",
                           "Separate management/model key scopes; both providers served quota and model requests after restart.",
                           "Fresh store: one fictional authorization and renewal per provider. Only renewed tokens were accepted.",
                           "Migrated store: original fixture port, server ID, public account IDs/indices and both keys; confirmed Codex rotation accepted and superseded token refused. No Easy data files or migration archive copied."],
              "not_tested": ["Production handoff (imported fixture journal confirmations were simulated)", "Real macOS login, launchd or Keychain", "Live T3 or provider traffic",
                             "Restore or upgrade after uninstall", "Other Easy workflows"]}
    data = json.dumps(result, indent=2)+"\n"
    if args.record:
        target = ROOT/"build/standalone-evidence.json"
        target.parent.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile("w", dir=target.parent, delete=False) as f:
            f.write(data); f.flush(); os.fsync(f.fileno())
        os.replace(f.name, target)
    print(data, end="")


if __name__ == "__main__":
    main()

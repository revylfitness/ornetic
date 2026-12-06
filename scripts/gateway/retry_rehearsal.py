#!/usr/bin/env python3
"""Compare outbound credentials and client outcomes on the pinned v8 core and an imported Swift vault."""
from __future__ import annotations

import argparse
import contextlib
import hashlib
import http.client
import http.server
import json
import pathlib
import shutil
import subprocess
import tempfile
import threading
from dataclasses import dataclass

from client_rehearsal import NAMES, ROOT, answer, env, free_port, sandbox, service

PIN = "5104191e63ad738f459b33cd492c43b61356302b9b1498f9e9ef416b5d910b12"
KEY, MANAGEMENT, TEXT = "fixture-client", "fixture-management", "Retry fixture completed."
ACCOUNTS = {"claude": ["fixture-c1", "fixture-c2", "fixture-c3"], "codex": ["fixture-o1"]}


@dataclass(frozen=True)
class Case:
    name: str
    provider: str
    failures: int  # -1: every attempt fails
    attempts: int
    rounds: int = 3
    limit: int = 0
    interval: int = 30
    strategy: str = "round-robin"
    refusal: int = 429
    hint: int | None = None
    stream: bool = False
    fast_entitlement: bool = False
    reset: int | None = None


CASES = [
    Case("Claude recovers in round two", "claude", 3, 4),
    Case("Claude exhausts four rounds", "claude", -1, 12),
    Case("Codex stream recovers before output", "codex", 1, 2, stream=True),
    Case("Codex returns the final rate limit and retry hint", "codex", -1, 4, hint=7),
    Case("Codex quota reset takes precedence over the header", "codex", -1, 4, hint=7, reset=17),
    Case("Claude numeric retry hint includes grace", "claude", -1, 4, limit=1, hint=4),
    Case("One credential per round, zero wait interval", "claude", -1, 4, limit=1, interval=0),
    Case("Fill-first restarts at the first eligible credential", "claude", 4, 5, limit=2, strategy="fill-first"),
    Case("Zero additional rounds still permits one full pass", "claude", -1, 3, rounds=0),
    Case("Single additional round", "codex", -1, 2, rounds=1),
    Case("Service unavailable before output", "claude", 3, 4, refusal=503),
    Case("Zero rounds still permits transient same-round failover", "claude", 1, 2, rounds=0, refusal=503),
    Case("Invalid request is terminal", "claude", -1, 1, refusal=400),
    Case("Fast-mode entitlement 429 is terminal", "claude", -1, 1, fast_entitlement=True),
]


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        doc = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        case = self.server.case
        expected = "/messages" if case.provider == "claude" else "/responses"
        assert self.path.split("?")[0].endswith(expected) and doc["model"] == NAMES[case.provider]
        account = self.headers.get("x-api-key") or self.headers.get("Authorization", "").removeprefix("Bearer ")
        assert account in ACCOUNTS[case.provider], "non-fixture credential"
        self.server.calls.append(account)
        failed = case.failures < 0 or len(self.server.calls) <= case.failures
        status = case.refusal if failed else 200
        content_type = "application/json"
        if failed:
            typ = {400: "invalid_request_error", 429: "rate_limit_error", 503: "api_error"}[status]
            reason = "Usage credits are required for fast mode." if case.fast_entitlement else "Fictional upstream rejection."
            out = {"error": {"type": typ, "message": reason}}
            if case.provider == "claude":
                out["type"] = "error"
            elif status == 429:
                out["error"].update(type="usage_limit_reached", code="usage_limit_reached")
                if case.reset is not None:
                    out["error"]["resets_in_seconds"] = case.reset
        elif case.provider == "claude":
            out = {"id": "msg_fixture", "type": "message", "role": "assistant", "model": doc["model"],
                   "content": [{"type": "text", "text": TEXT}], "stop_reason": "end_turn",
                   "usage": {"input_tokens": 1, "output_tokens": 2}}
        else:
            content_type = "text/event-stream"
            response = {"id": "resp_fixture", "object": "response", "status": "completed", "model": doc["model"],
                        "output": [{"id":"item_fixture", "type":"message", "role":"assistant",
                                    "content":[{"type":"output_text", "text":TEXT}]}]}
            event = json.dumps({"type": "response.completed", "response": response})
            out = ("event: response.completed\ndata: " + event + "\n\n").encode()
        data = out if isinstance(out, bytes) else json.dumps(out).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if failed and case.hint is not None:
            self.send_header("Retry-After", str(case.hint))
        self.end_headers()
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            self.wfile.write(data)


def exercise(port, stub, case):
    stub.case, stub.calls = case, []
    if case.provider == "claude":
        path = "/v1/messages"
        doc = {"max_tokens": 16, "messages": [{"role": "user", "content": "Fixture."}]}
    else:
        path = "/v1/responses"
        doc = {"input": "Fixture."}
    doc.update(model=NAMES[case.provider], stream=case.stream)
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=6)
    try:
        conn.request("POST", path, json.dumps(doc), {"Authorization": "Bearer "+KEY, "Content-Type":"application/json"})
        res = conn.getresponse()
        data = res.read()
        if res.status != 200:
            error = json.loads(data)["error"]
            kind = (error["type"], error.get("code"), error.get("resets_in_seconds"), error["message"] if case.fast_entitlement else None)
        elif case.stream:
            events = [json.loads(line[5:]) for line in data.splitlines() if line.startswith(b"data:") and line[5:].strip() != b"[DONE]"]
            done, = [e["response"] for e in events if e["type"] == "response.completed"]
            assert done["status"] == "completed" and done["model"] == NAMES[case.provider]
            kind = done["output"][0]["content"][0]["text"]
        else:
            message = json.loads(data)
            assert message["model"] == NAMES[case.provider] and message["stop_reason"] == "end_turn"
            kind = message["content"][0]["text"]
        hint = res.getheader("Retry-After")
        if case.provider == "claude" and case.hint and res.status == 429:
            assert hint is not None and case.hint < int(hint) <= case.hint + 30, (case.name, hint)
            hint = "within v8 grace window"
        return (stub.calls.copy(), res.status, kind, hint)
    finally:
        conn.close()


def config(case, port):
    return {"config-version": 8, "server": {"host": "127.0.0.1", "port": port},
            "management": {"secret-key": MANAGEMENT, "disable-control-panel": True}, "access": {"api-keys": [KEY]},
            "oauth": {"auth-dir": "../accounts"}, "routing": {"strategy": case.strategy, "cooldown": {"disable-cooling": True},
            "retry": {"request-retry": case.rounds, "max-retry-credentials": case.limit, "max-retry-interval": case.interval}}}


def imported_fixture(vault, base, conf, *, opaque_indices=False, panel=None):
    vault.mkdir(mode=0o700)
    core = vault/"easy/cpa-core"
    core.mkdir(parents=True)
    accounts = vault/"easy/accounts"
    accounts.mkdir()
    (core/"config.yaml").write_text(json.dumps(conf))
    if panel is not None:
        (core/"static").mkdir(); (core/"static/management.html").write_bytes(panel)
    bindings = []
    for provider, keys in ACCOUNTS.items():
        for key in keys:
            file = key + ".json"
            (accounts/file).write_text(json.dumps({"type":provider, "access_token":key}))
            # The v8 fixture synthesizes API-key IDs from (key, base, proxy, prefix, headers).
            # Give Swift the SAME public IDs so that comparing actual token order is meaningful.
            kind = provider + ":apikey"
            suffix = hashlib.sha256("\0".join([kind, key, base, "", "", ""]).encode()).hexdigest()[:12]
            bindings.append({"file":file,"id":kind+":"+suffix,"index":suffix if opaque_indices else key,"models":[NAMES[provider]]})
    manifest = vault/"bindings.json"
    manifest.write_text(json.dumps(bindings))
    manifest.chmod(0o600)
    subprocess.run([ROOT/".build/debug/GatewayLab", "seed-import", vault], check=True)


def run(bindir, reference):
    with tempfile.TemporaryDirectory(prefix="ornetic-retry-") as tmp, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream) as stub:
        root = pathlib.Path(tmp).resolve()
        binary = root/"reference"
        shutil.copy2(reference, binary)
        if hashlib.sha256(binary.read_bytes()).hexdigest() != PIN:
            raise ValueError("Retry rehearsal requires the pinned 8.1.6 ARM64 reference")
        thread = threading.Thread(target=stub.serve_forever, daemon=True)
        thread.start()
        try:
            base = f"http://127.0.0.1:{stub.server_port}"
            worker = bindir/"OrneticGateway"
            for i, case in enumerate(CASES):
                folder = root/str(i)
                folder.mkdir()
                refdir = folder/"reference"
                refdir.mkdir()
                port = free_port()
                conf = config(case, port)
                (refdir/"accounts").mkdir()
                keys = {provider: [{"name":"fixture-"+provider,"base-url":base,"keys":[{"api-key":k} for k in group],
                                    "models":[{"name":NAMES[provider],"alias":NAMES[provider]}]}]
                        for provider, group in ACCOUNTS.items()}
                cfg = refdir/"config.yaml"
                cfg.write_text(json.dumps({**conf,"oauth":{"auth-dir":str(refdir/"accounts")},"api-keys":keys}))
                ref = [*sandbox([stub.server_port], root, binary, allow_bind=True), binary, "-config", cfg]
                def reference_ready(_):
                    status, catalog = answer(port, "/v1/models", KEY)
                    listed = {m["id"] for m in catalog.get("data", [])}
                    return port if status == 200 and set(NAMES.values()) <= listed else None
                with service(ref, refdir, reference_ready, env(refdir)):
                    expected = exercise(port, stub, case)
                assert len(expected[0]) == case.attempts, (case.name, expected)
                assert expected[1] == (case.refusal if case.failures < 0 else 200), (case.name, expected)
                if expected[1] == 200:
                    assert expected[2] == TEXT
                vault = folder/"ornetic-vault"
                imported_fixture(vault, base, conf)
                def ready(proc):
                    row = json.loads((vault/"ready.json").read_bytes())
                    return row["port"] if row["pid"] == proc.pid else None
                cmd = [*sandbox([stub.server_port],root,worker,allow_bind=True), worker, "--rehearsal", vault, base, "0"]
                with service(cmd, folder, ready, env(folder)) as candidate:
                    actual = exercise(candidate, stub, case)
                assert actual == expected, f"{case.name}: Swift {actual}, v8 {expected}"
                print(f"PASS {case.name}: {', '.join(actual[0])} → HTTP {actual[1]}", flush=True)
        finally:
            stub.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", type=pathlib.Path, default=ROOT/".build/debug")
    parser.add_argument("--reference", type=pathlib.Path, required=True)
    args = parser.parse_args()
    run(args.bin.resolve(), args.reference.resolve())

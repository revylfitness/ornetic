#!/usr/bin/env python3
"""Bounded offline acceptance. Never registers anything or sends a request to the incumbent."""
import argparse,datetime,hashlib,json,os,pathlib,platform,re,subprocess,sys,time
from build_manifest import digest,input_digest,source_digest
ROOT=pathlib.Path(__file__).resolve().parents[2]
ap=argparse.ArgumentParser();ap.add_argument("--reference",required=True,type=pathlib.Path);ap.add_argument("--t3",required=True,type=pathlib.Path);ap.add_argument("--bundle",type=pathlib.Path,default=ROOT/"build/Ornetic.app");ap.add_argument("--out",type=pathlib.Path,default=ROOT/".build/gateway-evidence.json")
ap.add_argument("--core-source",required=True,type=pathlib.Path,help="Unmodified pinned 8.1.6 checkout for the independent recovery reader")
ap.add_argument("--easy-source",required=True,type=pathlib.Path,help="Easy 0.3.120 source with the pinned Rust pricing engine and catalog")
ap.add_argument("--panel",type=pathlib.Path,help="Published Management Center v1.29.5 HTML (default: static/management.html beside the reference)")
a=ap.parse_args();app=a.bundle.resolve();helper=app/"Contents/Library/Helpers";scripts=ROOT/"scripts/gateway"
manifest=json.loads((app/"Contents/Resources/GatewayBuild.json").read_text())
if source_digest()!=manifest["source_sha256"]:raise SystemExit("The source used by the test tools differs from the signed bundle. Rebuild before recording results.")
for name,expected in manifest["helpers"].items():
    assert hashlib.sha256((helper/name).read_bytes()).hexdigest()==expected
assert subprocess.check_output(["git","-C",a.t3,"rev-parse","HEAD"],text=True).strip()=="ca81b7b97a1c4b91e5ac25768d0f6629f37732fd"
env=dict(os.environ,ORNETIC_T3_CHECKOUT=str(a.t3.resolve()),PYTHONDONTWRITEBYTECODE="1")
cmds=[("signatures",["/usr/bin/codesign","--verify","--deep","--strict",app]),
      ("fixture-builder",["swift","build","-j","8","--force-resolved-versions","--product","GatewayLab"]),("swift-unit",["swift","test","-j","8","--filter","Gateway"]),
      ("native-spare-port",[helper/"OrneticGatewayRehearsal","3","1"]),("t3-swift-http",[sys.executable,scripts/"http_rehearsal.py",helper]),
      ("pinned-clients-and-v8",[sys.executable,scripts/"client_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("credential-retry-rounds",[sys.executable,scripts/"retry_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("http-encodings",[sys.executable,scripts/"wire_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("usage-queue",[sys.executable,scripts/"queue_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("management-panel",[sys.executable,scripts/"panel_rehearsal.py","--bin",helper,"--reference",a.reference,"--panel",a.panel or a.reference.parent/"static/management.html"]),
      ("media-affinity",[sys.executable,scripts/"media_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("codex-images",[sys.executable,scripts/"image_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("responses-websocket",[sys.executable,scripts/"socket_rehearsal.py","--bin",helper,"--reference",a.reference,"--t3",a.t3]),
      ("provider-contracts",[sys.executable,scripts/"provider_contracts.py","--bin",helper,"--reference",a.reference,"--source",a.core_source]),
      ("history-readback",[sys.executable,scripts/"history_rehearsal.py"]),
      ("historical-key-groups",[sys.executable,scripts/"history_groups.py"]),
      ("price-oracle",[sys.executable,scripts/"pricing_contract.py",a.easy_source]),
      ("final-copy-transfer",[sys.executable,scripts/"transfer_rehearsal.py","--bin",helper,"--reference",a.reference]),
      ("stream-pressure",[sys.executable,scripts/"pressure_rehearsal.py",helper]),("supervisor-and-oauth",[sys.executable,scripts/"supervisor_rehearsal.py",helper]),
      ("trial-budgets",[sys.executable,scripts/"trial_rehearsal.py",helper]),
      ("single-generation-clients",[sys.executable,scripts/"pilot_rehearsal.py",helper,a.t3]),
      ("incumbent-grant-reader",[sys.executable,scripts/"receipt_rehearsal.py",a.core_source]),
      ("controller-kill-recovery",[sys.executable,scripts/"fault_rehearsal.py",helper]),
      ("installation",[sys.executable,scripts/"installation_rehearsal.py",app]),
      ("login-receipt-verifier",[sys.executable,scripts/"login_receipt_contract.py"])]
results={"date":datetime.datetime.now(datetime.timezone.utc).isoformat(),"macOS":platform.mac_ver()[0],"arch":platform.machine(),"build":manifest,
         "app_executable_sha256":digest(app/"Contents/MacOS/ProfileDeck"),
         "verification_sha256":input_digest([*filter(pathlib.Path.is_file,scripts.glob("*")),*sorted((ROOT/"Tests/GatewayTests").glob("*.swift"))]),
         "pinned":{"t3_beta":"0.1.12","t3_source":"ca81b7b97a1c4b91e5ac25768d0f6629f37732fd","easy":"0.3.120",
                   "core":"8.1.6","core_source":"0aaf6d1c3a9eb28979145d13c831637254319c92","claude":"2.1.332","codex":"0.172.0"},
         "scope":"isolated fixtures; live trial not attempted","results":[]}
for name,cmd in cmds:
    start=time.monotonic()
    try:p=subprocess.run(cmd,env=env,cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=180)
    except subprocess.TimeoutExpired as exc:
        raw=exc.output or b"";rc=124
    else:raw=p.stdout;rc=p.returncode
    (ROOT/".build"/("offline-"+name+".log")).write_bytes(raw)
    assertions=[line for line in raw.decode(errors="replace").splitlines() if line.startswith(("PASS ","MATCH ","OPEN ","Verified isolated")) or re.search(r"Executed [1-9][0-9]* tests, with 0 failures|^\s*Tests\s+[1-9][0-9]* passed \(",line)]
    results["results"].append({"check":name,"result":"passed" if rc==0 else "failed","seconds":round(time.monotonic()-start,2),"assertions":list(dict.fromkeys(x.strip() for x in assertions))})
    print(name,results["results"][-1]["result"],flush=True)
    if rc:break
a.out.write_text(json.dumps(results,indent=2)+"\n")
if any(check["result"]!="passed" for check in results["results"]):raise SystemExit(1)

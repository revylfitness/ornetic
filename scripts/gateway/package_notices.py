"""Collect the checked-out license and attribution files for every resolved SwiftPM pin."""
import json, pathlib, shutil, subprocess, sys
repo=pathlib.Path(__file__).resolve().parents[2]
dest=pathlib.Path(sys.argv[1]);dest.mkdir(parents=True,exist_ok=True)
pins=json.loads((repo/"Package.resolved").read_text())["pins"]
for pin in pins:
    project=pin["identity"];matches=[p for p in (repo/".build/checkouts").iterdir() if p.name.lower()==project.lower()]
    if len(matches)!=1:raise SystemExit("Missing dependency checkout: "+project)
    path=matches[0];rev=subprocess.check_output(["git","-C",path,"rev-parse","HEAD"],text=True).strip()
    if rev!=pin["state"]["revision"]:raise SystemExit("Wrong dependency checkout: "+project)
    files=[p for p in path.iterdir() if p.is_file() and p.name.upper().startswith(("LICENSE","LICENCE","COPYING","NOTICE"))]
    if not files:raise SystemExit("Missing dependency license: "+project)
    target=dest/project;target.mkdir(exist_ok=True)
    for f in files:shutil.copy2(f,target/f.name)
shutil.copy2(repo/"Package.resolved",dest/"SwiftPM-pins.json")

#!/usr/bin/env python3
"""Package a locally signed test candidate and standalone console observer. Never installs it."""
import argparse, json, os, pathlib, shutil, subprocess, tempfile
from build_manifest import digest, source_digest
from login_rehearsal import signed_candidate

ROOT=pathlib.Path(__file__).resolve().parents[2]
def package(app,output):
    pin=signed_candidate(app)
    manifest=app/"Contents/Resources/GatewayBuild.json"; meta=json.loads(manifest.read_bytes())
    if meta["source_sha256"]!=source_digest():raise ValueError("Rebuild the app from this checkout before packaging.")
    output.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".login-kit-",dir=output) as tmp:
        root=pathlib.Path(tmp);directory=root/"kit";directory.mkdir()
        subprocess.run(["/usr/bin/ditto",app,directory/"Ornetic.app"],check=True)
        for name in ("login_rehearsal.py","install_bundle.py"):
            shutil.copyfile(ROOT/"scripts/gateway"/name,directory/name)
        shutil.copyfile(ROOT/"docs/local-api/macos-login.md",directory/"START-HERE.md")
        (directory/"candidate.json").write_text(json.dumps(pin,indent=2)+"\n")
        archive=root/"test.zip"
        subprocess.run(["/usr/bin/ditto","-c","-k","--sequesterRsrc",directory,archive],check=True)
        unpacked=root/"readback"
        subprocess.run(["/usr/bin/ditto","-x","-k",archive,unpacked],check=True)
        extracted=unpacked/"Ornetic.app"
        if signed_candidate(extracted)!=pin:
            raise ValueError("Archive signature or signed build did not survive extraction.")
        for name in ("candidate.json","START-HERE.md","login_rehearsal.py","install_bundle.py"):
            if (unpacked/name).read_bytes()!=(directory/name).read_bytes():raise ValueError("Missing kit file: "+name)
        checksum=digest(archive)
        target=output/("Ornetic-login-"+checksum[:12]+".zip")
        os.replace(archive,target)
        target.with_suffix(".sha256").write_text(checksum+"  "+target.name+"\n")
    print(target)

if __name__=="__main__":
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bundle",type=pathlib.Path,default=ROOT/"build/Ornetic.app")
    ap.add_argument("--out",type=pathlib.Path,default=ROOT/"build/login-rehearsal")
    args=ap.parse_args();package(args.bundle.resolve(),args.out.resolve())

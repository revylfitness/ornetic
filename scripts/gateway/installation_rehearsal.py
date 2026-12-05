#!/usr/bin/env python3
"""Use the same signed-bundle installer, without user login registration or a real Applications folder."""
import hashlib,pathlib,subprocess,sys,tempfile
from install_bundle import install
root=pathlib.Path(__file__).resolve().parents[2]
app=pathlib.Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/"build/Ornetic.app"
def run():
    with tempfile.TemporaryDirectory(prefix="ornetic-install-") as tmp:
        folder=pathlib.Path(tmp);dst=folder/"Applications/Ornetic.app";v=folder/"ornetic-store";archive=folder/"backups"
        first=install(app,dst,v,archive,True);assert dst.exists() and not (first/"Ornetic.app").exists()
        subprocess.run([root/".build/debug/GatewayLab","seed",v],check=True)
        prior=v.joinpath("state.sealed").read_bytes()
        next=install(app,dst,v,archive,True);assert (next/"Ornetic.app").is_dir() and (next/"sealed/state.sealed").read_bytes()==prior
        inode=dst.stat().st_ino
        try:install(app,dst,v,archive,True,True);raise AssertionError("fault not injected")
        except ValueError as err:assert "Fictional failure" in str(err)
        assert dst.stat().st_ino==inode and prior==v.joinpath("state.sealed").read_bytes()
        print("PASS clean isolated installation, verified replacement, prior signed runtime/sealed data retention, failed post-swap restoration")
if __name__=="__main__":run()

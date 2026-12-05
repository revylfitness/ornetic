"""Attach source provenance and exact signed helper digests to the enclosing bundle."""
import hashlib,json,pathlib,subprocess,sys
repo=pathlib.Path(__file__).resolve().parents[2]
def digest(p):
    h=hashlib.sha256()
    with p.open("rb") as f:
        while chunk:=f.read(1<<20):h.update(chunk)
    return h.hexdigest()
def input_digest(inputs):
    tree=hashlib.sha256()
    for p in sorted(inputs):tree.update((str(p.relative_to(repo))+"\0"+digest(p)+"\n").encode())
    return tree.hexdigest()

def source_digest():
    return input_digest([repo/"Package.swift",repo/"Package.resolved",repo/"scripts/bundle.sh",*filter(pathlib.Path.is_file,(repo/"Sources").rglob("*")),*filter(pathlib.Path.is_file,(repo/"Resources").rglob("*"))])

if __name__=="__main__":
    app=pathlib.Path(sys.argv[1])
    result={"format":1,"source_sha256":source_digest(),"base_commit":subprocess.check_output(["git","-C",repo,"rev-parse","HEAD"],text=True).strip(),
        "sdk":subprocess.check_output(["xcrun","--sdk","macosx","--show-sdk-version"],text=True).strip(),
        "swift":subprocess.check_output(["swift","--version"],text=True).splitlines()[0],
        "helpers":{f.name:digest(f) for f in sorted((app/"Contents/Library/Helpers").iterdir()) if f.is_file()}}
    (app/"Contents/Resources/GatewayBuild.json").write_text(json.dumps(result,indent=2,sort_keys=True)+"\n")

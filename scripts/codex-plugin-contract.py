#!/usr/bin/env python3
"""Native Codex contract. No login, ambient HOME, Git network or real account fixtures."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

CLI_DIGEST = "f30a99714dc984876864239ef60563949b1e21421a7c9180422f51fd39186bc6"


def snapshot(root):
    return {str(p.relative_to(root)): (p.lstat().st_mode, os.readlink(p) if p.is_symlink()
            else hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "")
            for p in root.rglob("*")}


class Fixture:
    def __init__(self, root, binary):
        self.root = root.resolve()
        self.out = self.root / "scratch"
        self.member = self.root / "fabricated-member"
        self.other = self.root / "second-member"
        self.repo = self.out / "source"
        for p in [self.out, self.member, self.other, self.repo, self.out/"home", self.out/"cwd"]:
            p.mkdir(mode=0o700)
        self.cli = self.out / "codex"
        shutil.copy2(binary, self.cli)
        assert hashlib.sha256(self.cli.read_bytes()).hexdigest() == CLI_DIGEST, "unsupported Codex build"
        (self.other/"denied-canary").write_text("synthetic")
        self.env = {"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","HOME": str(self.out/"home"),
                    "CODEX_HOME":str(self.member),"TMPDIR":str(self.out),"GIT_CONFIG_NOSYSTEM":"1",
                    "GIT_CONFIG_GLOBAL":str(self.out/"config"),"GIT_ALLOW_PROTOCOL":"file",
                    "GIT_TERMINAL_PROMPT":"0","LC_ALL":"C","DO_NOT_TRACK":"1"}
        for k in ["CONFIG","CACHE","STATE","DATA"]:
            self.env["XDG_"+k+"_HOME"]=str(self.out/k.lower())
        for k in ["AUTHOR","COMMITTER"]:
            self.env["GIT_"+k+"_NAME"]="Fixture"
            self.env["GIT_"+k+"_EMAIL"]="fixture@example.invalid"
        self.url="https://github.com/ornetic-fixture/catalog.git"

    def profile(self, writable=False):
        # Independent outer boundary on every fixture process, including Git used to build fixtures.
        q=lambda p: json.dumps(str(p))
        return '(version 1)\n(allow default)\n(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.security.agent"))\n(deny network*)\n(deny file-read* (subpath '+q(Path.home().resolve())+') (subpath '+q(self.other)+'))\n(deny file-write*)\n(allow file-write* (literal "/dev/null") (subpath '+q(self.out)+')'+((' (subpath '+q(self.member)+')') if writable else '')+')'

    def command(self, argv, writable=False, cwd=None, ok=True):
        assert self.member.parent==self.root and self.env["HOME"]==str(self.out/"home")
        p=subprocess.run(["/usr/bin/sandbox-exec","-p",self.profile(writable),*map(str,argv)],
                         env=self.env,cwd=cwd or self.out/"cwd",capture_output=True,timeout=25)
        if ok and p.returncode:
            raise AssertionError((Path(str(argv[0])).name,p.returncode,p.stderr.decode()[-800:]))
        return p

    def git(self, *args):
        return self.command(["/usr/bin/git",*args],cwd=self.repo).stdout.decode().strip()

    def codex(self, *args, writable=False):
        p=self.command([self.cli,*args,"--json"],writable=writable)
        return json.loads(p.stdout)

    def release(self, version, bad=False, keep_off=False):
        entries=[]
        for name in ["emil","pstack","unused"]:
            folder=self.repo/name
            selected=version if name!="pstack" or not keep_off else "1.0.0"
            for filename,contents in {
                ".cursor-plugin/plugin.json":json.dumps({"name":name,"version":selected,"description":"Fixture"}),
                "skills/check/SKILL.md":"---\nname: check\ndescription: Fixture\n---\n"+selected,
            }.items():
                dest=folder/filename;dest.parent.mkdir(parents=True,exist_ok=True);dest.write_text(contents)
            entries.append({"name":name,"source":"./absent" if bad and name=="pstack" else "./"+name})
        d=self.repo/".cursor-plugin";d.mkdir(exist_ok=True)
        (d/"marketplace.json").write_text(json.dumps({"name":"fixture","owner":{"name":"Fixture"},"plugins":entries}))
        self.git("add","--all");self.git("commit","-qm",version);return self.git("rev-parse","HEAD")

    def version(self,name):
        d=self.member/"plugins/cache/fixture"/name
        return sorted(p.name for p in d.iterdir() if p.is_dir() and not p.name.startswith(".")) if d.exists() else []

    def startup(self):
        """Only the fixture may initialize app-server; the product never does this to inspect a member."""
        self.git("init","-qb","main")
        self.git("config","--global","url."+self.repo.as_uri()+".insteadOf",self.url)
        self.release("1.0.0")
        pinned=self.out/"pinned-source"
        self.git("clone","--no-local","-q",str(self.repo),str(pinned))
        def change_pinned(version):
            catalog=pinned/".cursor-plugin/marketplace.json"
            data=json.loads(catalog.read_text());data["name"]="pinned";catalog.write_text(json.dumps(data))
            manifest=pinned/"emil/.cursor-plugin/plugin.json"
            pkg=json.loads(manifest.read_text());pkg["version"]=version;manifest.write_text(json.dumps(pkg))
            self.command(["/usr/bin/git","add","--all"],cwd=pinned)
            self.command(["/usr/bin/git","commit","-qm",version],cwd=pinned)
            return self.command(["/usr/bin/git","rev-parse","HEAD"],cwd=pinned).stdout.decode().strip()
        sha=change_pinned("1.0.0")
        other="https://github.com/ornetic-fixture/pinned.git"
        self.git("config","--global","url."+pinned.as_uri()+".insteadOf",other)
        self.codex("plugin","marketplace","add",self.url,writable=True)
        self.codex("plugin","marketplace","add",other,"--ref",sha,writable=True)
        for plugin in ["emil@fixture","pstack@fixture","emil@pinned"]:
            self.codex("plugin","add",plugin,writable=True)
        cfg=self.member/"config.toml"
        cfg.write_text(cfg.read_text().replace('[plugins."pstack@fixture"]\nenabled = true','[plugins."pstack@fixture"]\nenabled = false'))
        before=cfg.read_bytes()
        self.release("2.0.0");change_pinned("2.0.0")
        proc=subprocess.Popen(["/usr/bin/sandbox-exec","-p",self.profile(True),str(self.cli),"app-server"],
                              env=self.env,cwd=self.out/"cwd",stdin=subprocess.PIPE,stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL,start_new_session=True)
        try:
            for message in [{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ornetic-fixture","version":"1"}}},{"method":"initialized","params":{}}]:
                proc.stdin.write((json.dumps(message)+"\n").encode());proc.stdin.flush()
            end=time.monotonic()+12
            while time.monotonic()<end and (self.version("emil")!=["2.0.0"] or self.version("pstack")!=["2.0.0"]):
                time.sleep(.05)
            assert self.version("emil")==self.version("pstack")==["2.0.0"]
            assert (self.member/"plugins/cache/pinned/emil/1.0.0").is_dir()
            assert not (self.member/"plugins/cache/pinned/emil/2.0.0").exists()
            assert not self.version("unused") and before==cfg.read_bytes()
        finally:
            proc.stdin.close()
            with contextlib.suppress(ProcessLookupError): os.killpg(proc.pid,signal.SIGTERM)
            try: proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(ProcessLookupError): os.killpg(proc.pid,signal.SIGKILL)
                proc.wait()
        print("Independent startup: moving and disabled plugins refreshed, full commit and missing entries preserved.",flush=True)

    def run(self):
        assert self.command(["/bin/cat",self.other/"denied-canary"],ok=False).returncode!=0
        assert self.command(["/usr/bin/touch",self.member/"forbidden"],ok=False).returncode!=0
        assert self.command(["/usr/bin/touch",self.out/"allowed"]).returncode==0
        self.git("init","-qb","main")
        self.git("config","--global","url."+self.repo.as_uri()+".insteadOf",self.url)
        self.release("1.0.0")
        assert self.codex("plugin","marketplace","add",self.url,writable=True)["marketplaceName"]=="fixture"
        for n in ["emil","pstack"]:
            assert self.codex("plugin","add",n+"@fixture",writable=True)["version"]=="1.0.0"
        config=self.member/"config.toml"
        config.write_text(config.read_text().replace('[plugins."pstack@fixture"]\nenabled = true','[plugins."pstack@fixture"]\nenabled = false'))
        before=snapshot(self.member)
        listing=self.codex("plugin","list","--available")
        markets=self.codex("plugin","marketplace","list")
        assert self.codex("plugin","list")["installed"]
        assert [p for p in listing["installed"] if p["pluginId"]=="pstack@fixture" and not p["enabled"]]
        assert before==snapshot(self.member),"read-only discovery changed the target"
        print("Read-only listings and cancelled prepare: zero member changes; fixtures and canaries passed.",flush=True)
        if os.environ.get("PD_CODEX_CONTRACT_SHAPES")=="1": print(json.dumps([markets,listing],indent=2))
        self.release("2.0.0")
        mirror=self.out/"frozen.git";self.git("clone","--bare","--no-local",str(self.repo),str(mirror))
        self.release("3.0.0",keep_off=True)
        self.git("config","--global","--remove-section","url."+self.repo.as_uri())
        self.git("config","--global","url."+mirror.as_uri()+".insteadOf",self.url)
        saved=config.read_bytes()
        response=self.codex("plugin","marketplace","upgrade","fixture",writable=True)
        assert response["errors"]==[] and self.version("emil")==self.version("pstack")==["2.0.0"]
        assert config.read_bytes()==saved
        self.git("config","--global","--remove-section","url."+mirror.as_uri());shutil.rmtree(mirror)
        self.git("config","--global","url."+self.repo.as_uri()+".insteadOf",self.url)
        self.codex("plugin","marketplace","upgrade","fixture",writable=True)
        assert self.version("emil")==["3.0.0"] and self.version("pstack")==["1.0.0"] and config.read_bytes()==saved
        self.release("4.0.0",bad=True)
        failed=self.command([self.cli,"plugin","marketplace","upgrade","fixture","--json"],True,ok=False)
        assert failed.returncode!=0 and config.read_bytes()==saved
        # Never replay as recovery: this read alone identifies the inconsistent fixture.
        assert self.version("pstack")==["1.0.0"] and self.version("emil")==["4.0.0"]
        print("Frozen revision, independent later native upgrade, disabled sibling and failed upgrade: passed.",flush=True)


if __name__=="__main__":
    binary=Path(sys.argv[1] if len(sys.argv)>1 else shutil.which("codex") or "").resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="ornetic-codex-contract-",dir="/private/tmp") as temp:
        Fixture(Path(temp),binary).run()
    with tempfile.TemporaryDirectory(prefix="ornetic-codex-startup-",dir="/private/tmp") as temp:
        Fixture(Path(temp),binary).startup()

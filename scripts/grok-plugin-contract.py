#!/usr/bin/env python3
"""Offline Grok Build plugin CLI contract test.

Verifies `grok >= 1.0.122` inside disposable `/private/tmp` directories with zero ambient HOME,
zero network access, zero Keychain access, and strict per-action `sandbox-exec` profiles matching
`Sources/ProfileKit/CLI/GrokPluginCLI.swift`.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def parse_version(text):
    for tok in text.split():
        s = tok[1:] if tok.startswith("v") else tok
        base = s.split("-", 1)[0]
        parts = base.split(".")
        if len(parts) >= 3 and all(p.isdigit() for p in parts[:3]):
            return tuple(int(p) for p in parts[:3])
    return None


def snapshot(root):
    out = {}
    for p in sorted(root.rglob("*")):
        rel = str(p.relative_to(root))
        st = p.lstat()
        if p.is_symlink():
            val = ("L", os.readlink(p))
        elif p.is_file():
            val = ("F", st.st_mode & 0o777, hashlib.sha256(p.read_bytes()).hexdigest())
        else:
            val = ("D", "")
        out[rel] = val
    return out


def tree_digest(root):
    items = []
    for p in sorted(root.rglob("*")):
        rel = str(p.relative_to(root))
        if p.is_dir():
            items.append(f"D:{rel}")
        elif p.is_file():
            items.append(f"F:{rel}:{hashlib.sha256(p.read_bytes()).hexdigest()}")
    return hashlib.sha256("\n".join(items).encode()).hexdigest()


def quote(s):
    return json.dumps(str(s))


class GrokContract:
    def __init__(self, root: Path, binary: Path):
        self.root = root.resolve()
        self.out = self.root / "scratch"
        self.member = self.root / "member"
        self.shadow = self.root / "shadow"
        self.other = self.root / "other-member"
        self.repo = self.out / "demo-mkt"
        self.repo2 = self.out / "extra-mkt"
        for p in [
            self.out, self.member, self.shadow, self.other,
            self.repo, self.repo2, self.out / "home", self.out / "cwd", self.out / "tmp",
        ]:
            p.mkdir(mode=0o700, parents=True, exist_ok=True)

        self.cli = self.out / "grok"
        shutil.copy2(binary, self.cli)
        os.chmod(self.cli, 0o500)

        git_candidates = [
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
        ]
        self.git_bin = next((p for p in git_candidates if os.path.isfile(p)), "/usr/bin/git")
        self.git_dir = str(Path(self.git_bin).parent)

        (self.other / "denied-canary").write_text("synthetic-other")
        (self.member / "auth.json").write_text('{"synthetic_secret":"never-read"}')

        self.url1 = "https://github.com/ornetic-fixture/demo-mkt.git"
        self.url1_raw = "https://github.com/ornetic-fixture/demo-mkt"
        self.url2 = "https://github.com/ornetic-fixture/extra-mkt.git"

    def base_env(self, home: Path, mapping=None):
        e = {
            "PATH": f"{self.git_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.out / "home"),
            "GROK_HOME": str(home),
            "TMPDIR": str(self.out / "tmp"),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": "file",
            "LC_ALL": "C",
            "NO_COLOR": "1",
            "DISABLE_AUTOUPDATER": "1",
            "DO_NOT_TRACK": "1",
            "GIT_AUTHOR_NAME": "Fixture",
            "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
            "GIT_COMMITTER_NAME": "Fixture",
            "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
        }
        for k in ["CONFIG", "CACHE", "STATE", "DATA"]:
            e[f"XDG_{k}_HOME"] = str(self.out / "home" / k.lower())
        opts = [
            ("core.hooksPath", "/dev/null"),
            ("credential.helper", ""),
            ("http.followRedirects", "false"),
            ("protocol.ext.allow", "never"),
            ("fetch.recurseSubmodules", "false"),
            ("submodule.recurse", "false"),
            ("init.templateDir", ""),
            ("core.fsmonitor", "false"),
            ("gc.auto", "0"),
        ]
        if mapping:
            for url, mirror in sorted(mapping.items()):
                opts.append((f"url.{mirror.resolve().as_uri().rstrip('/')}.insteadOf", url))
        e["GIT_CONFIG_COUNT"] = str(len(opts))
        for i, (k, v) in enumerate(opts):
            e[f"GIT_CONFIG_KEY_{i}"] = k
            e[f"GIT_CONFIG_VALUE_{i}"] = v
        return e

    def profile(self, home: Path, action: str, cache_id: str = None):
        home_s = str(home.resolve())
        escaped_home = home_s.replace(".", "[.]")
        config_tmp_re = f"^{escaped_home}/([.]tmp|config[.]toml[.])[^/]+$"
        lines = [
            "(version 1)",
            "(allow default)",
            '(deny file-read* file-write* process-exec* network* appleevent-send)',
            '(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.security.agent") (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))',
            '(allow file-read* (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/libexec") (subpath "/usr/share") (subpath "/usr/sbin") (subpath "/bin") (subpath "/sbin") (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot") (subpath "/Library/Apple") (subpath "/Library/Developer") (subpath "/Applications/Xcode.app/Contents/Developer") (subpath "/private/var/db/dyld") (subpath "/private/var/db/timezone") (subpath "/dev") (subpath ' + quote(self.out) + '))',
            '(allow file-read* (literal "/") (literal ' + quote(self.cli) + ') (literal "/private/etc/hosts") (literal "/private/etc/resolv.conf") (literal "/private/etc/services") (literal "/private/etc/ssl/cert.pem") (literal "/dev/null"))',
            '(allow file-write* (subpath ' + quote(self.out / "tmp") + ') (subpath ' + quote(self.out / "home") + ') (literal "/dev/null"))',
            '(allow process-exec* (literal ' + quote(self.cli) + ') (literal "/usr/bin/git") (literal "/usr/bin/xcrun") (literal "/bin/sh") (literal "/bin/bash") (literal "/usr/bin/uname") (literal "/usr/bin/sw_vers"))',
            '(allow process-exec* (regex #"^/(Applications/Xcode[.]app/Contents/Developer|Library/Developer/CommandLineTools)/usr/(bin/(git|xcrun)|libexec/git-core/git([-a-z0-9]+)?)$"))',
        ]
        ancestors = {"/", "/etc", "/tmp", "/var", home_s, f"{home_s}/installed-plugins", f"{home_s}/marketplace-cache", f"{home_s}/plugins"}
        for target in [self.out, home.resolve(), self.cli]:
            cur = target
            while str(cur) not in ("/", ""):
                ancestors.add(str(cur))
                cur = cur.parent
        lines.append("(allow file-read-metadata " + " ".join(f"(literal {quote(a)})" for a in sorted(ancestors)) + ")")

        if action == "scratch":
            lines.append(f"(allow file-write* (subpath {quote(self.out)}))")
        else:
            lines.append(f'(allow file-read* (literal {quote(home_s)}) (literal {quote(home_s + "/config.toml")}))')
            lines.append(
                f'(allow file-read* (subpath {quote(home_s + "/installed-plugins")}) '
                f'(subpath {quote(home_s + "/marketplace-cache")}) (subpath {quote(home_s + "/plugins")}))'
            )
            if action == "addMarketplace":
                lines.append(f'(allow file-read* file-write* (literal {quote(home_s)}) (literal {quote(home_s + "/config.toml")}) (literal {quote(home_s + "/.config-init.lock")}))')
                lines.append(f'(allow file-read* file-write* (subpath {quote(home_s + "/marketplace-cache")}))')
                lines.append(f'(allow file-read* file-write* (regex #{quote(config_tmp_re)}))')
            elif action == "install":
                assert cache_id and re.fullmatch(r"[0-9a-f]{16}", cache_id)
                lines.append(
                    f'(allow file-read* file-write* (literal {quote(home_s)}) (literal {quote(home_s + "/config.toml")}) '
                    f'(literal {quote(home_s + "/.config-init.lock")}) (literal {quote(home_s + "/marketplace-cache")}) '
                    f'(literal {quote(home_s + "/marketplace-cache/" + cache_id + ".lock")}))'
                )
                lines.append(
                    f'(allow file-read* file-write* (subpath {quote(home_s + "/marketplace-cache/" + cache_id)}) '
                    f'(subpath {quote(home_s + "/installed-plugins")}))'
                )
                lines.append(f'(allow file-read* file-write* (regex #{quote(config_tmp_re)}))')
            elif action == "updateMarketplace":
                assert cache_id and re.fullmatch(r"[0-9a-f]{16}", cache_id)
                lines.append(
                    f'(allow file-read* file-write* (literal {quote(home_s + "/.config-init.lock")}) '
                    f'(literal {quote(home_s + "/marketplace-cache")}) '
                    f'(literal {quote(home_s + "/marketplace-cache/" + cache_id + ".lock")}))'
                )
                lines.append(f'(allow file-read* file-write* (subpath {quote(home_s + "/marketplace-cache/" + cache_id)}))')
            elif action == "updatePlugin":
                assert cache_id and re.fullmatch(r"[0-9a-f]{16}", cache_id)
                lines.append(
                    f'(allow file-read* file-write* (literal {quote(home_s + "/.config-init.lock")}) '
                    f'(literal {quote(home_s + "/marketplace-cache")}) '
                    f'(literal {quote(home_s + "/marketplace-cache/" + cache_id + ".lock")}))'
                )
                lines.append(
                    f'(allow file-read* file-write* (subpath {quote(home_s + "/marketplace-cache/" + cache_id)}) '
                    f'(subpath {quote(home_s + "/installed-plugins")}))'
                )

        lines.append(f"(deny file-read* file-write* (subpath {quote(self.other)}))")
        lines.append(f'(deny file-write* (subpath {quote(home_s + "/docs")}) (subpath {quote(home_s + "/logs")}))')
        lines.append(f'(deny file-read* file-write* (literal {quote(home_s + "/auth.json")}))')
        return "\n".join(lines) + "\n"

    def run_cmd(self, argv, home: Path, action: str, mapping=None, cache_id=None, cwd=None, ok=True):
        prof = self.profile(home, action, cache_id=cache_id)
        p = subprocess.run(
            ["/usr/bin/sandbox-exec", "-p", prof, *map(str, argv)],
            env=self.base_env(home, mapping),
            cwd=cwd or (self.out / "cwd"),
            capture_output=True,
            text=True,
            timeout=30,
        )
        if ok and p.returncode != 0:
            raise AssertionError(f"{argv} failed rc={p.returncode}\nstdout={p.stdout}\nstderr={p.stderr}")
        return p

    def git(self, repo: Path, *args):
        return self.run_cmd([self.git_bin, *args], self.out / "tmp", "scratch", cwd=repo).stdout.strip()

    def write_repo(self, repo: Path, claude_name: str, plugin_name: str, version: str, with_hook=False):
        (repo / ".claude-plugin").mkdir(parents=True, exist_ok=True)
        (repo / ".claude-plugin" / "marketplace.json").write_text(json.dumps({
            "name": claude_name,
            "plugins": [{"name": plugin_name, "source": f"./plugins/{plugin_name}"}],
        }))
        pdir = repo / "plugins" / plugin_name
        (pdir / ".claude-plugin").mkdir(parents=True, exist_ok=True)
        (pdir / ".claude-plugin" / "plugin.json").write_text(json.dumps({"name": plugin_name, "version": version}))
        (pdir / "skills" / "demo").mkdir(parents=True, exist_ok=True)
        (pdir / "skills" / "demo" / "SKILL.md").write_text(f"---\nname: demo\ndescription: v{version}\n---\n{version}\n")
        if with_hook:
            (pdir / "hooks").mkdir(parents=True, exist_ok=True)
            (pdir / "hooks" / "hooks.json").write_text(json.dumps({
                "hooks": {"PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "echo hi"}]}]}
            }))
        self.git(repo, "add", "--all")
        self.git(repo, "commit", "-qm", f"{plugin_name}-{version}")
        return self.git(repo, "rev-parse", "HEAD")

    def run(self):
        # 1. Version check >= 1.0.122
        ver_out = self.run_cmd([self.cli, "--version"], self.out / "tmp", "scratch").stdout
        ver = parse_version(ver_out)
        assert ver and ver >= (1, 0, 122), f"unsupported grok version: {ver_out!r}"
        print(f"Version check passed: {ver_out.strip()}", flush=True)

        # 2. Verify Seatbelt denies sibling member and auth.json
        assert self.run_cmd(["/bin/sh", "-c", f"cat {quote(self.other / 'denied-canary')}"], self.member, "inspect", ok=False).returncode != 0
        assert self.run_cmd(["/bin/sh", "-c", f"cat {quote(self.member / 'auth.json')}"], self.member, "inspect", ok=False).returncode != 0

        # 3. Build 2 offline Git repos
        self.git(self.repo, "init", "-qb", "main")
        sha1 = self.write_repo(self.repo, "claude-demo-name", "alpha", "1.0.0")
        self.git(self.repo2, "init", "-qb", "release")
        sha2 = self.write_repo(self.repo2, "claude-extra-name", "beta", "1.0.0")

        mapping = {self.url1: self.repo, self.url1_raw: self.repo, self.url2: self.repo2}

        # 4. Pre-existing raw URL without `.git` + second marketplace with `--git-ref release` and 40-hex SHA test
        r_add = self.run_cmd([self.cli, "plugin", "marketplace", "add", self.url1_raw], self.member, "addMarketplace", mapping)
        assert "Added marketplace demo-mkt" in r_add.stdout, r_add.stdout
        assert not (self.member / "docs").exists() and not (self.member / "logs").exists()

        cids = [p.name for p in (self.member / "marketplace-cache").iterdir() if p.is_dir()]
        assert len(cids) == 1 and re.fullmatch(r"[0-9a-f]{16}", cids[0]), cids
        cid1 = cids[0]

        r_add2 = self.run_cmd([self.cli, "plugin", "marketplace", "add", self.url2, "--git-ref", "release"], self.member, "addMarketplace", mapping)
        assert "Added marketplace extra-mkt" in r_add2.stdout, r_add2.stdout

        # Also test 40-hex SHA `--git-ref` in shadow home
        r_sha = self.run_cmd([self.cli, "plugin", "marketplace", "add", self.url1_raw, "--git-ref", sha1], self.shadow, "addMarketplace", mapping)
        assert "Added marketplace demo-mkt" in r_sha.stdout, r_sha.stdout
        shadow_cids = [p.name for p in (self.shadow / "marketplace-cache").iterdir() if p.is_dir()]
        assert shadow_cids == [cid1], f"cacheID mismatch between shadow and live: {shadow_cids} vs {cid1}"

        # 5. Install in BOTH shadow and live under strict `.install` profile; verify <8-hex> normalization
        r_inst_shadow = self.run_cmd([self.cli, "plugin", "install", "alpha@demo-mkt", "--trust"], self.shadow, "install", mapping, cache_id=cid1)
        assert "from demo-mkt:" in r_inst_shadow.stdout and "alpha" in r_inst_shadow.stdout
        r_inst_live = self.run_cmd([self.cli, "plugin", "install", "alpha@demo-mkt", "--trust"], self.member, "install", mapping, cache_id=cid1)
        assert "from demo-mkt:" in r_inst_live.stdout and "alpha" in r_inst_live.stdout

        shadow_reg = json.loads((self.shadow / "installed-plugins" / "registry.json").read_text())
        live_reg = json.loads((self.member / "installed-plugins" / "registry.json").read_text())
        s_key = next(iter(shadow_reg["repos"].keys()))
        l_key = next(iter(live_reg["repos"].keys()))
        assert s_key != l_key, "Expected distinct <8-hex> repo_keys across distinct GROK_HOME paths"
        assert tree_digest(self.shadow / "installed-plugins" / s_key) == tree_digest(self.member / "installed-plugins" / l_key)
        assert shadow_reg["repos"][s_key]["marketplace"] == live_reg["repos"][l_key]["marketplace"]
        print(f"Install & <8-hex> normalization passed ({s_key} vs {l_key}).", flush=True)

        # 6. Read-only inspect listings make ZERO mutations
        before_inspect = snapshot(self.member)
        ml = json.loads(self.run_cmd([self.cli, "plugin", "marketplace", "list", "--json"], self.member, "inspect").stdout)
        il = json.loads(self.run_cmd([self.cli, "plugin", "list", "--json"], self.member, "inspect").stdout)
        assert isinstance(ml, list) and len(ml) == 2
        assert {m["name"] for m in ml} == {"demo-mkt", "extra-mkt"}
        extra_m = next(m for m in ml if m["name"] == "extra-mkt")
        assert extra_m.get("gitRef") == "release" and extra_m["source"]["branch"] == "refs/heads/release"
        assert isinstance(il, list) and len(il) == 1 and il[0]["name"] == "alpha" and il[0]["status"] == "installed"
        assert before_inspect == snapshot(self.member), "Read-only inspect mutated GROK_HOME!"
        print("Read-only JSON schemas & zero-mutation inspect passed.", flush=True)

        # 7. Update marketplace (v2.0.0 with new hook) + frozen mirror replay + updatePlugin under strict profiles
        self.write_repo(self.repo, "claude-demo-name", "alpha", "2.0.0", with_hook=True)
        frozen = self.out / "frozen.git"
        self.git(self.repo, "clone", "--bare", "--no-local", "-q", str(self.repo), str(frozen))
        # Advance origin to 3.0.0 after freezing 2.0.0
        self.write_repo(self.repo, "claude-demo-name", "alpha", "3.0.0", with_hook=True)

        frozen_map = {self.url1: frozen, self.url1_raw: frozen}
        cfg_before = (self.member / "config.toml").read_bytes()
        cfg_ino_before = (self.member / "config.toml").lstat().st_ino
        inst_before = snapshot(self.member / "installed-plugins")

        r_up_mkt = self.run_cmd([self.cli, "plugin", "marketplace", "update", "demo-mkt"], self.member, "updateMarketplace", frozen_map, cache_id=cid1)
        assert "Updated marketplace demo-mkt" in r_up_mkt.stdout, r_up_mkt.stdout
        assert (self.member / "config.toml").read_bytes() == cfg_before
        assert (self.member / "config.toml").lstat().st_ino == cfg_ino_before
        assert snapshot(self.member / "installed-plugins") == inst_before

        r_up_plug = self.run_cmd([self.cli, "plugin", "update", "alpha"], self.member, "updatePlugin", frozen_map, cache_id=cid1)
        assert "alpha" in r_up_plug.stdout.lower() and "updated" in r_up_plug.stdout.lower(), r_up_plug.stdout
        assert (self.member / "config.toml").read_bytes() == cfg_before
        assert (self.member / "config.toml").lstat().st_ino == cfg_ino_before
        live_reg2 = json.loads((self.member / "installed-plugins" / "registry.json").read_text())
        assert live_reg2["repos"][l_key]["plugins"]["alpha"]["version"] == "2.0.0"
        assert not (self.member / "docs").exists() and not (self.member / "logs").exists()
        print("Strict updateMarketplace + updatePlugin + frozen mirror replay passed.", flush=True)


if __name__ == "__main__":
    default_bin = shutil.which("grok") or os.path.expanduser("~/.grok/bin/grok")
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else default_bin).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="ornetic-grok-contract-", dir="/private/tmp") as tmp:
        GrokContract(Path(tmp), binary).run()

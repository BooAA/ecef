#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""End-to-end test: install ecef as an Emacs package, then its native bundle.

Everything runs in private HOME/XDG directories under a temp dir, with a
before/after mtime guard on the real home directory.  The Lisp comes from
this working tree, replayed into a throwaway local git repository as the
release history would look: a version-bump commit (old `Version:' header,
no pin), the release commit (header = `ecef-version', `ecef-native-pin'
describing the bundle under test, tagged), and a later development
commit.  If the working tree already carries a pin, it must match the
bundle.  The native bundle is a `make dist' artifact served from a local
HTTP server.  Checked outcomes:

  A. `package-vc-install' :last-release from the file:// clone checks out
     the release commit (pinned Lisp) and byte-compiles cleanly (tests
     excluded via lisp/.elpaignore).  First GUI run: `ecef-open' asks y/n
     with version + size, downloads the bundle, verifies it against the
     pin, installs it into the package directory and opens a page that
     paints.  Second GUI run: no prompt, page paints with the installed
     bundle.
  B. ELPA tarball (`make elpa' at the release commit) via
     `package-install-file': `ecef-install-native-from-file' installs the
     bundle next to the Lisp files (flat layout) and a page paints.
  C. `use-package' :vc with no :rev from the same clone installs the
     release commit (pinned Lisp) and loads; the native state is reported
     as missing, without errors.

Usage:
  tests/test_native_install.py --native-tarball DIST/ecef-native-v1.4.0-linux-x86_64.tar.gz --display :193
  tests/test_native_install.py --self-test
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, ".."))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import test_dist_smoke as smoke  # noqa: E402
import test_isolation  # noqa: E402
from wayland_portal_e2e import diff_home_snapshots, snapshot_home  # noqa: E402

PRELUDE_COMMON = r"""
(require 'package)
(package-initialize)
(require 'ecef)
(setq ecef-native-download-url (getenv "ECEF_SMOKE_BASE"))
(unless (ecef-native--pin-valid-p)
  (error "Installed Lisp carries no valid native bundle pin: %S" ecef-native-pin))
(defun ecef-test--log (fmt &rest args)
  (with-temp-buffer
    (insert (apply #'format fmt args) "\n")
    (append-to-file (point-min) (point-max) (getenv "ECEF_TEST_LOG"))))
"""

PRELUDE_ANSWER_YES = PRELUDE_COMMON + r"""
(advice-add 'y-or-n-p :override
            (lambda (prompt) (ecef-test--log "PROMPT %s" prompt) t))
"""

PRELUDE_NO_PROMPT = PRELUDE_COMMON + r"""
(advice-add 'y-or-n-p :override
            (lambda (prompt) (ecef-test--log "UNEXPECTED-PROMPT %s" prompt) nil))
"""

PRELUDE_FROM_FILE = PRELUDE_NO_PROMPT + r"""
(ecef-install-native-from-file (getenv "ECEF_TEST_TARBALL"))
"""


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def bundle_facts(tarball: str) -> dict:
    """Version, sha256, size and unpacked size of a native bundle tarball."""
    version = ""
    unpacked = 0
    with tarfile.open(tarball, "r:gz") as tf:
        for m in tf:
            if m.isfile():
                unpacked += m.size
            if m.name == "build/BUILD-MANIFEST":
                for line in tf.extractfile(m).read().decode().splitlines():
                    if line.startswith("bundle_version: "):
                        version = line.split()[1].lstrip("v").split("+")[0]
    if not version:
        raise RuntimeError(f"{tarball}: no bundle_version in build/BUILD-MANIFEST")
    return {
        "version": version,
        "sha256": sha256_file(tarball),
        "size": os.path.getsize(tarball),
        "unpacked": unpacked,
    }


def lisp_version() -> str:
    with open(os.path.join(ECEF_ROOT, "lisp", "ecef.el"), encoding="utf-8") as f:
        for line in f:
            if line.startswith('(defconst ecef-version "'):
                return line.split('"')[1]
    raise RuntimeError("ecef-version not found in lisp/ecef.el")


PIN_RE = re.compile(r"\(defconst ecef-native-pin\s*\(list :version (?:nil|\"[^\"]*\")\s+"
                    r":sha256 (?:nil|\"[^\"]*\")\s+:size (?:nil|\d+)\s+"
                    r":unpacked-size (?:nil|\d+)\)")
HEADER_RE = re.compile(r"^;; Version: .*$", re.MULTILINE)


def pin_form(facts) -> str:
    if facts is None:
        return ("(defconst ecef-native-pin\n  (list :version nil\n        :sha256 nil\n"
                "        :size nil\n        :unpacked-size nil)")
    return (f'(defconst ecef-native-pin\n  (list :version "{facts["version"]}"\n'
            f'        :sha256 "{facts["sha256"]}"\n        :size {facts["size"]}\n'
            f'        :unpacked-size {facts["unpacked"]})')


def committed_pin(root: str):
    """Return the working tree's pin as a facts-like dict, or None if unpinned."""
    with open(os.path.join(root, "lisp", "ecef-native.el"), encoding="utf-8") as f:
        m = re.search(r'\(defconst ecef-native-pin\s*\(list :version "([^"]+)"\s+'
                      r':sha256 "([0-9a-f]+)"\s+:size (\d+)\s+:unpacked-size (\d+)\)', f.read())
    if not m:
        return None
    return {"version": m.group(1), "sha256": m.group(2), "size": int(m.group(3)),
            "unpacked": int(m.group(4))}


def rewrite(path: str, regex, replacement: str) -> None:
    with open(path, encoding="utf-8") as f:
        text = f.read()
    new, n = regex.subn(lambda _m: replacement, text, count=1)
    if n != 1:
        raise RuntimeError(f"{path}: pattern not found: {regex.pattern[:40]}")
    with open(path, "w", encoding="utf-8") as f:
        f.write(new)


def make_local_repo(dest: str, facts: dict) -> tuple:
    """Replay this working tree as bump -> release (pinned, tagged) -> dev commits.

    Return (file:// URL, release commit id, newest commit id)."""
    files = subprocess.run(["git", "ls-files", "-z"], cwd=ECEF_ROOT, check=True,
                           capture_output=True).stdout.decode().split("\0")
    for rel in filter(None, files):
        src = os.path.join(ECEF_ROOT, rel)
        if not os.path.lexists(src):
            continue
        dst = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst, follow_symlinks=False)
    env = dict(os.environ, GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
               GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid",
               GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")

    def git(*cmd):
        return subprocess.run(["git", *cmd], cwd=dest, check=True, env=env,
                              capture_output=True, text=True).stdout.strip()

    ecef_el = os.path.join(dest, "lisp", "ecef.el")
    native_el = os.path.join(dest, "lisp", "ecef-native.el")
    git("init", "-q", "-b", "main")
    # 1. Version bump: Lisp `Version:' header still names the previous release.
    rewrite(ecef_el, HEADER_RE, ";; Version: 0.0.0")
    rewrite(native_el, PIN_RE, pin_form(None))
    git("add", "-A")
    git("commit", "-q", "-m", "release: bump version")
    # 2. Release commit: header + pin, tagged.
    rewrite(ecef_el, HEADER_RE, f";; Version: {facts['version']}")
    rewrite(native_el, PIN_RE, pin_form(facts))
    git("commit", "-q", "-am", "release: pin native bundle")
    release = git("rev-parse", "HEAD")
    git("tag", "-a", f"v{facts['version']}", "-m", "release")
    # 3. Later development commit.
    with open(os.path.join(dest, "README.md"), "a", encoding="utf-8") as f:
        f.write("\n")
    git("commit", "-q", "-am", "docs: development after the release")
    return "file://" + dest, release, git("rev-parse", "HEAD")


def private_env(home: str) -> dict:
    env = test_isolation.build_clean_env(
        overrides={
            "HOME": home,
            "XDG_CONFIG_HOME": os.path.join(home, ".config"),
            "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
            "XDG_CACHE_HOME": os.path.join(home, ".cache"),
            "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
            "GSETTINGS_BACKEND": "memory",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
        },
        inherit_private_audio=True,
    )
    os.makedirs(home, exist_ok=True)
    return env


def stop_gpg_agent(home: str) -> None:
    """Stop the gpg-agent package.el starts for signature checks in HOME."""
    gnupg = os.path.join(home, ".emacs.d", "elpa", "gnupg")
    if os.path.isdir(gnupg) and shutil.which("gpgconf"):
        subprocess.run(["gpgconf", "--homedir", gnupg, "--kill", "gpg-agent"],
                       env=private_env(home), capture_output=True, timeout=30)


def batch_emacs(emacs: str, home: str, form: str, timeout: int = 300) -> str:
    try:
        r = subprocess.run([emacs, "-Q", "--batch", "--eval", form], env=private_env(home),
                           cwd="/tmp", capture_output=True, text=True, timeout=timeout)
    finally:
        stop_gpg_agent(home)
    out = r.stdout + r.stderr
    if r.returncode != 0:
        raise RuntimeError(f"batch Emacs failed (rc={r.returncode}):\n{out[-3000:]}")
    return out


def compile_log_form(body: str) -> str:
    """Run BODY, then print *Compile-Log* (with byte-compile errors) between markers."""
    return ("(progn " + body +
            " (princ \"\\n==COMPILE-LOG==\\n\")"
            " (when (get-buffer \"*Compile-Log*\")"
            "   (princ (with-current-buffer \"*Compile-Log*\" (buffer-string)))))")


def check_compile_log(out: str, what: str) -> None:
    log = out.split("==COMPILE-LOG==", 1)[-1]
    bad = [line for line in log.splitlines() if "Error" in line or "Warning" in line]
    if bad:
        raise RuntimeError(f"{what}: byte-compilation reported problems:\n" + "\n".join(bad[:20]))


def leftovers(root: str) -> list:
    return [e for e in os.listdir(root) if e.startswith(".ecef-native-")]


def gui_case(name: str, work: str, home: str, pkg_root: str, prelude: str, args, facts: dict,
             served: bool) -> list:
    """Boot GUI Emacs with PRELUDE; return the lines it logged."""
    case_dir = os.path.join(work, name)
    os.makedirs(case_dir)
    prelude_el = os.path.join(case_dir, "prelude.el")
    with open(prelude_el, "w", encoding="utf-8") as f:
        f.write(prelude)
    log = os.path.join(case_dir, "test.log")
    open(log, "w").close()
    url_path = f"/v{facts['version']}/ecef-native-v{facts['version']}-linux-x86_64.tar.gz"
    files = {url_path: args.native_tarball} if served else {}
    env = {k: v for k, v in private_env(home).items()
           if k.startswith(("HOME", "XDG_", "GIT_"))}
    env.update({
        "ECEF_TEST_TARBALL": os.path.abspath(args.native_tarball),
        "ECEF_TEST_LOG": log,
    })
    # run_emacs_boot_smoke overrides HOME/XDG with its own dirs unless we
    # pass ours back in through extra_env (applied last).
    res = smoke.run_emacs_boot_smoke(pkg_root, args.display, args.emacs, case_dir,
                                     prelude_el=prelude_el, files=files, extra_env=env,
                                     timeout=150.0)
    with open(log, encoding="utf-8") as f:
        lines = f.read().splitlines()
    print(f"[PASS] {name}: page painted (title={res.get('title')!r}, "
          f"module={os.path.relpath(res['module'], pkg_root)})")
    return lines


def installed_rev(pkg: str) -> str:
    return subprocess.run(["git", "-C", pkg, "rev-parse", "HEAD"], check=True,
                          capture_output=True, text=True).stdout.strip()


def check_installed_release(pkg: str, release: str, newest: str, facts: dict, what: str) -> str:
    """The checkout must carry the pin for FACTS; return which commit it is.

    :last-release should pick the release commit.  Emacs whose
    `vc-git-last-change' mishandles main files in a subdirectory (lisp/)
    finds no release revision and installs the newest commit instead;
    the release process keeps the newest commit pinned too (bump and pin
    commits are pushed together), so both are acceptable here."""
    rev = installed_rev(pkg)
    if rev not in (release, newest):
        raise RuntimeError(f"{what} installed {rev}, expected {release} (release) or {newest} (newest)")
    if committed_pin(pkg) != facts:
        raise RuntimeError(f"{what}: installed Lisp pin {committed_pin(pkg)} != bundle {facts}")
    return "release commit" if rev == release else "newest commit (no release revision found)"


def case_package_vc(work: str, url: str, release: str, newest: str, args, facts: dict) -> None:
    home = os.path.join(work, "home-vc")
    out = batch_emacs(args.emacs, home, compile_log_form(
        "(require 'package) (package-initialize)"
        f" (package-vc-install '(ecef :url \"{url}\" :lisp-dir \"lisp\") :last-release)"))
    check_compile_log(out, "package-vc-install")
    pkg = os.path.join(home, ".emacs.d", "elpa", "ecef")
    which = check_installed_release(pkg, release, newest, facts, "package-vc :last-release")
    for rel in ("lisp/ecef.elc", "lisp/ecef-native.elc", "lisp/ecef-autoloads.el"):
        if not os.path.isfile(os.path.join(pkg, rel)):
            raise RuntimeError(f"package-vc-install: missing {rel}")
    if any(f.endswith(".elc") for f in os.listdir(os.path.join(pkg, "lisp", "test"))):
        raise RuntimeError("package-vc-install byte-compiled lisp/test (ignored by .elpaignore)")
    if os.path.exists(os.path.join(pkg, "build")):
        raise RuntimeError("package-vc-install unexpectedly created build/")
    print(f"[PASS] A: package-vc-install :last-release -> {which}, pinned; "
          "clean byte-compile, tests skipped")

    lines = gui_case("A1-first-run", work, home, pkg, PRELUDE_ANSWER_YES, args, facts, True)
    prompts = [l for l in lines if l.startswith("PROMPT ")]
    if len(prompts) != 1:
        raise RuntimeError(f"A1: expected exactly one y/n prompt, got {lines}")
    want = f"native bundle v{facts['version']}"
    if want not in prompts[0] or "MB download" not in prompts[0]:
        raise RuntimeError(f"A1: prompt lacks version/size: {prompts[0]!r}")
    if leftovers(pkg):
        raise RuntimeError(f"A1: temporary install files left: {leftovers(pkg)}")
    if not os.path.isfile(os.path.join(pkg, "build", "BUILD-MANIFEST")):
        raise RuntimeError("A1: bundle not installed in the package directory")
    print(f"[PASS] A1: prompted once ({prompts[0][7:]!r}), installed into {pkg}/build")

    lines = gui_case("A2-second-run", work, home, pkg, PRELUDE_NO_PROMPT, args, facts, False)
    if lines:
        raise RuntimeError(f"A2: unexpected prompt with the bundle installed: {lines}")
    print("[PASS] A2: restart uses the installed bundle without prompting")


def case_elpa(work: str, repo: str, release: str, args, facts: dict) -> None:
    home = os.path.join(work, "home-elpa")
    out_dir = os.path.join(work, "elpa-out")
    src = os.path.join(work, "elpa-src")
    os.makedirs(src)
    archive = subprocess.run(["git", "-C", repo, "archive", release], check=True,
                             capture_output=True).stdout
    subprocess.run(["tar", "-x", "-C", src], input=archive, check=True)
    subprocess.run(["make", "-s", "elpa", f"ELPA_OUT={out_dir}", f"EMACS={args.emacs}"],
                   cwd=src, check=True, capture_output=True, env=private_env(home))
    tar = os.path.join(out_dir, f"ecef-{facts['version']}.tar")
    out = batch_emacs(args.emacs, home, compile_log_form(
        f"(require 'package) (package-initialize) (package-install-file \"{tar}\")"))
    check_compile_log(out, "package-install-file")
    pkg = os.path.join(home, ".emacs.d", "elpa", f"ecef-{facts['version']}")
    for rel in ("ecef.elc", "ecef-native.elc", "hints.js", "ecef.info", "dir"):
        if not os.path.isfile(os.path.join(pkg, rel)):
            raise RuntimeError(f"ELPA install: missing {rel}")
    print(f"[PASS] B: make elpa + package-install-file ({os.path.basename(tar)})")

    lines = gui_case("B1-from-file", work, home, pkg, PRELUDE_FROM_FILE, args, facts, False)
    if lines:
        raise RuntimeError(f"B1: unexpected prompt during offline install: {lines}")
    if not os.path.isfile(os.path.join(pkg, "build", "host", "ecef-host")) or leftovers(pkg):
        raise RuntimeError("B1: bundle not installed next to the Lisp files")
    print("[PASS] B1: ecef-install-native-from-file into the flat ELPA layout, no prompt")


def case_use_package(work: str, url: str, release: str, newest: str, args, facts: dict) -> None:
    home = os.path.join(work, "home-up")
    out = batch_emacs(args.emacs, home, compile_log_form(
        "(require 'package) (package-initialize) (require 'use-package)"
        f" (use-package ecef :vc (:url \"{url}\" :lisp-dir \"lisp\"))"
        " (require 'ecef)"
        " (princ (format \"\\nSTATUS=%S PINNED=%S\\n\""
        "  (ecef-native-status) (ecef-native--pin-valid-p)))"))
    check_compile_log(out, "use-package :vc")
    if "STATUS=(missing) PINNED=t" not in out:
        raise RuntimeError(f"C: unexpected native state after use-package :vc:\n{out[-1500:]}")
    pkg = os.path.join(home, ".emacs.d", "elpa", "ecef")
    which = check_installed_release(pkg, release, newest, facts, "C: use-package :vc")
    print(f"[PASS] C: use-package :vc (no :rev) -> {which}, pinned; loads")


def run_self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="ecef-native-selftest-") as tmp:
        build = os.path.join(tmp, "build")
        os.makedirs(build)
        with open(os.path.join(build, "BUILD-MANIFEST"), "w") as f:
            f.write("bundle_name: ecef-native\nbundle_version: v9.8.7+20261226-abc\n")
        tar = os.path.join(tmp, "n.tar.gz")
        with tarfile.open(tar, "w:gz") as tf:
            tf.add(build, arcname="build")
        facts = bundle_facts(tar)
        assert facts["version"] == "9.8.7", facts
        assert facts["size"] == os.path.getsize(tar) and len(facts["sha256"]) == 64
        assert check_compile_log("x\n==COMPILE-LOG==\n\nCompiling foo...\n", "t") is None
        try:
            check_compile_log("==COMPILE-LOG==\nfoo.el:1:1: Error: bad\n", "t")
        except RuntimeError:
            pass
        else:
            raise AssertionError("check_compile_log missed an Error line")
        # Pin/header rewriting round-trips on this tree's sources.
        lisp = os.path.join(tmp, "lisp")
        os.makedirs(lisp)
        for name in ("ecef.el", "ecef-native.el"):
            shutil.copy2(os.path.join(ECEF_ROOT, "lisp", name), lisp)
        rewrite(os.path.join(lisp, "ecef-native.el"), PIN_RE, pin_form(facts))
        assert committed_pin(tmp) == facts, committed_pin(tmp)
        rewrite(os.path.join(lisp, "ecef-native.el"), PIN_RE, pin_form(None))
        assert committed_pin(tmp) is None
        rewrite(os.path.join(lisp, "ecef.el"), HEADER_RE, ";; Version: 9.8.7")
    print("=== NATIVE INSTALL SELF-TEST PASSED ===")
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="ecef package + native bundle install E2E")
    ap.add_argument("--native-tarball", default="", help="ecef-native-*.tar.gz from make dist")
    ap.add_argument("--display", default=":193", help="private GPU X display (never :0/:20/$DISPLAY)")
    ap.add_argument("--emacs", default="", help="Emacs binary")
    ap.add_argument("--keep", action="store_true", help="keep the temp directory")
    ap.add_argument("--self-test", action="store_true", help="fast hermetic self-test")
    args = ap.parse_args(argv)
    if args.self_test:
        return run_self_test()
    if not args.native_tarball:
        ap.error("--native-tarball is required")
    args.display = smoke.validate_display_arg(args.display)
    args.emacs = args.emacs or smoke.default_emacs()
    args.native_tarball = os.path.abspath(args.native_tarball)
    facts = bundle_facts(args.native_tarball)
    if facts["version"] != lisp_version():
        raise RuntimeError(f"bundle v{facts['version']} != Lisp ecef-version {lisp_version()}")

    real_home = os.path.expanduser("~")
    home_before = snapshot_home(real_home)
    work = tempfile.mkdtemp(prefix=f"ecef-native-e2e-{os.getpid()}-")
    t0 = time.monotonic()
    failed = False
    try:
        pinned = committed_pin(ECEF_ROOT)
        if pinned is not None and pinned != facts:
            raise RuntimeError(f"committed ecef-native-pin {pinned} does not match the bundle {facts}")
        repo = os.path.join(work, "repo")
        url, release, newest = make_local_repo(repo, facts)
        case_package_vc(work, url, release, newest, args, facts)
        case_elpa(work, repo, release, args, facts)
        case_use_package(work, url, release, newest, args, facts)
    except Exception as exc:  # report, then run the home guard
        failed = True
        print(f"[FAIL] {exc}", file=sys.stderr, flush=True)
    finally:
        if args.keep:
            print(f">> kept {work}")
        else:
            shutil.rmtree(work, ignore_errors=True)
    # The user's session daemons keep running outside the private home:
    # WirePlumber records every PipeWire stream (any test playing audio on
    # this machine) and gvfsd-metadata journals file metadata.  Their state
    # files change without any process of this test writing to $HOME.
    session_daemon_state = (".local/state/wireplumber", ".local/share/gvfs-metadata")
    diffs = [d for d in diff_home_snapshots(home_before, snapshot_home(real_home))
             if not any(f"~/{p}" in d for p in session_daemon_state)]
    if diffs:
        failed = True
        print("[FAIL] Home-Hygiene Guard detected changes in real $HOME:", file=sys.stderr)
        for d in diffs[:30]:
            print(f"  {d}", file=sys.stderr)
    else:
        print(f"[PASS] Home-Hygiene Guard: 0 changes across {len(home_before)} real $HOME entries")
    if failed:
        return 1
    print(f"=== NATIVE INSTALL E2E PASSED ({time.monotonic() - t0:.1f}s) ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())

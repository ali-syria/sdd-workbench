"""Inside the image: claude-code-ensure and claude-code-wait against a local server."""
import hashlib
import http.server
import json
import os
import platform
import subprocess
import sys
import tempfile
import threading
import time

VERSION = "9.9.9"
PLAT = "linux-arm64" if platform.machine() in ("aarch64", "arm64") else "linux-x64"
# A shell script padded with random bytes, so its compressed form is large
# enough to be cut into several responses.
CLI = (b"#!/usr/bin/env bash\n[ \"$1\" = install ] && exit 0\necho \"9.9.9 stand-in $*\"\nexit 0\n"
       + os.urandom(300_000))
ZST = subprocess.run(["zstd", "-q", "-c"], input=CLI, capture_output=True, check=True).stdout
CHUNK = len(ZST) // 4 + 1
RANGES = []
CORRUPT = {"left": 0}


def manifest(data):
    return json.dumps({"platforms": {PLAT: {"checksum": hashlib.sha256(data).hexdigest(),
                                            "size": len(data)}}}).encode()


class Releases(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        files = {"/latest": VERSION.encode(),
                 f"/{VERSION}/manifest.json": manifest(CLI),
                 f"/{VERSION}/manifest.zst.json": manifest(ZST)}
        if self.path in files:
            body = files[self.path]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != f"/{VERSION}/{PLAT}/claude.zst":
            self.send_error(404)
            return
        wanted = self.headers.get("Range")
        start = int(wanted.split("=")[1].split("-")[0]) if wanted else 0
        RANGES.append(start)
        rest = ZST[start:]
        self.send_response(206 if wanted else 200)
        if wanted:
            self.send_header("Content-Range", f"bytes {start}-{len(ZST) - 1}/{len(ZST)}")
        self.send_header("Content-Length", str(len(rest)))
        self.end_headers()
        piece = rest[:CHUNK]
        if CORRUPT["left"]:
            CORRUPT["left"] -= 1
            piece = bytes(len(piece))
        time.sleep(0.5)
        self.wfile.write(piece)          # then close early: a dropped connection
        self.close_connection = True


FAILS = []


def check(label, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + label + ("" if ok else f"  {detail}"))
    if not ok:
        FAILS.append(label)


def reset():
    subprocess.run("rm -rf /claude-code/* /claude-code/.download /claude-code/.sdd-held; "
                   "ln -sfn /usr/local/bin/claude-code-wait ~/.local/bin/claude",
                   shell=True, check=True)
    RANGES.clear()


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Releases)
threading.Thread(target=server.serve_forever, daemon=True).start()
ENV = dict(os.environ, SDD_CLAUDE_RELEASES_URL=f"http://127.0.0.1:{server.server_port}",
           CLAUDE_CONFIG_DIR=tempfile.mkdtemp(), no_proxy="127.0.0.1")
CLAUDE = os.path.expanduser("~/.local/bin/claude")


def run(*argv):
    return subprocess.run(list(argv), env=ENV, capture_output=True, text=True, timeout=120)


# 1. A shell's `claude` before any install: it waits, installs, then runs.
reset()
r = run(CLAUDE, "--flag")
check("claude on an empty volume installs, then runs with its arguments",
      r.returncode == 0 and r.stdout.strip() == "9.9.9 stand-in --flag", r.stdout + r.stderr)
check("the dropped download was resumed, never restarted",
      len(RANGES) >= 4 and RANGES == sorted(set(RANGES)), RANGES)
check("nothing partial is left", not os.path.exists("/claude-code/.download"))

# 2. A partial download survives into the next run.
reset()
os.makedirs("/claude-code/.download")
open(f"/claude-code/.download/claude-{VERSION}-{PLAT}.zst", "wb").write(ZST[:CHUNK])
open("/claude-code/.download/version", "w").write(VERSION + "\n")
r = run("claude-code-ensure")
check("a kept partial download is continued from where it stopped",
      r.returncode == 0 and RANGES[:1] == [CHUNK], f"{RANGES} {r.stdout}{r.stderr}")

# 3. Two at once: one installs, the other waits for it.
reset()
procs = [subprocess.Popen(["claude-code-ensure"], env=ENV, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) for _ in range(2)]
outs = [p.communicate(timeout=120)[0] for p in procs]
check("two runs on one volume both succeed", all(p.returncode == 0 for p in procs), outs)
check("one of them waited rather than downloading too",
      sum("another install is running" in o for o in outs) == 1
      and RANGES == sorted(set(RANGES)), f"{RANGES} {outs}")

# 4. Bytes that do not match the checksum are never installed.
reset()
CORRUPT["left"] = 1
r = run("claude-code-ensure")
check("a corrupted download is fetched again and then verified",
      r.returncode == 0 and "does not match its checksum" in r.stdout, r.stdout + r.stderr)

# 5. No server: it fails, says so, and claude still explains itself.
reset()
ENV["SDD_CLAUDE_RELEASES_URL"] = "http://127.0.0.1:1"
r = run(CLAUDE)
check("with no network, claude fails with how to resume",
      r.returncode == 1 and "resume the download" in r.stderr, r.stdout + r.stderr)

sys.exit(len(FAILS))

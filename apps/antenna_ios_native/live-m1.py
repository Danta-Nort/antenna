#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""M1's live proof: the native app on the real core in an iPhone simulator on the build Mac, against a computer's node
on this host (as apps/antenna_desktop/integration_test/live_peer.py --mac does for the Flutter app).

This side starts a fresh `antennad` in a temporary folder, creates its node and a link invite, and starts the Mac's
side (live-m1-sim.sh run, through the Mac's job runner if it has one, LIVE_MAC_RUNNER; `xcodebuild test` runs the simulator headless). Once the phone has
joined it sends a message; it then waits for the phone's reply, and for the read mark of its own message (CONTROL
§44: the phone opened the chat). Exit code 0 only when the UI test passed and this side saw every step; the times
(UTC) of each step are printed.

  python3 apps/antenna_ios_native/live-m1.py [--bin <folder with antennad and antenna>] [--shots <folder>]

The Mac's copy of the app must be built first (live-m1-sim.sh build). LIVE_MAC_DIR names it on the Mac
(required: the folder of apps/antenna_ios_native there); LIVE_MAC_HOST the Mac's ssh host (required); LIVE_MAC_RUNNER a command prefix that queues the Mac job (optional).
"""

import argparse
import json
import os
import secrets
import shlex
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

PASSWORD = "password-of-the-computer-123"
PHONE = "phone"
SESSION_ENV = ("ANTENNA_DATA_DIR", "X_DATA_DIR", "ANTENNA_SOCKET", "X_SOCKET", "ANTENNA_LINKS_DIR", "X_LINKS_DIR",
               "ANTENNA_AGENT_TOKEN", "ANTENNA_AGENT_TOKEN_FILE", "X_AGENT_TOKEN")


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def log(msg):
    print(f"live-m1 {now()}: {msg}", flush=True)


class Node:
    def __init__(self, bindir, root):
        self.antenna = os.path.join(bindir, "antenna")
        self.dir = os.path.join(root, "node")
        self.env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV}
        args = [os.path.join(bindir, "antennad"), "--data-dir", self.dir, "--links-dir", os.path.join(root, "links"),
                "--relay", "n0"]
        self.log_path = os.path.join(root, "antennad.log")
        with open(self.log_path, "ab") as f:
            self.proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=f,
                                         env={**self.env, "ANTENNAD_LOG": "warn,antenna_core=info,antennad=info"})
        sock = os.path.join(self.dir, "antennad.sock")
        t = time.monotonic()
        while not os.path.exists(sock):
            if self.proc.poll() is not None or time.monotonic() - t > 30:
                raise SystemExit(f"antennad did not start, see {self.log_path}")
            time.sleep(0.05)

    def cli(self, *args, password=False, check=True):
        out = subprocess.run([self.antenna, "--data-dir", self.dir, "--json", *args,
                              *(["--password-stdin"] if password else [])],
                             input=f"{PASSWORD}\n" if password else "", capture_output=True, text=True,
                             env=self.env, timeout=120)
        lines = [ln for ln in out.stdout.splitlines() if ln.startswith("{")]
        v = json.loads(lines[-1]) if lines else {}
        if check and out.returncode != 0:
            raise SystemExit(f"antenna {' '.join(args)}: exit {out.returncode}: {out.stdout} {out.stderr}")
        return v

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(15)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default=os.environ.get("LIVE_BIN", os.path.join(here, "..", "..", "target", "debug")))
    ap.add_argument("--shots", help="copy the screenshots here")
    ap.add_argument("--wait", type=int, default=int(os.environ.get("LIVE_WAIT", "14400")),
                    help="seconds to wait for the Mac's turn and the test (default 4 h)")
    a = ap.parse_args()
    host = os.environ["LIVE_MAC_HOST"]
    mac_dir = os.environ["LIVE_MAC_DIR"]
    nonce = secrets.token_hex(4)
    root = tempfile.mkdtemp(prefix="antenna-live-m1-")
    node = Node(a.bin, root)
    mac_out = f"{mac_dir}/build/live-m1-{nonce}"
    ok = False
    try:
        node.cli("init", password=True)
        node.cli("login", password=True)
        ttl = f"{a.wait // 60 + 30}m"
        inv = node.cli("invite", "--detach", "--kind", "link", "--trust", "3", "--label", PHONE, "--ttl", ttl,
                       password=True)
        link = inv["link"]
        log(f"invite {inv['id']}, nonce {nonce}")
        q = shlex.quote
        kind = os.environ.get("LIVE_HEAVY_KIND", "quiet")
        config = q(os.environ.get("LIVE_CONFIG", "Debug"))
        when = q(os.environ.get("LIVE_HEAVY_WHEN", ""))
        serial = q(os.environ.get("LIVE_SERIAL", ""))
        remote = (f"cd {mac_dir} && mkdir -p {mac_out} && HEAVY_KIND={kind} HEAVY_PRIORITY=3 LIVE_CONFIG={config} "
                  f"HEAVY_WHEN={when} LIVE_SERIAL={serial} "
                  f"nohup {os.environ.get('LIVE_MAC_RUNNER', '')} "
                  f"./live-m1-sim.sh run {q(link)} {nonce} {mac_out} </dev/null >{mac_out}/run.log 2>&1 & echo $!")
        pid = subprocess.run(["ssh", host, remote], capture_output=True, text=True, timeout=60).stdout.strip()
        log(f"the Mac's side started (pid {pid}, log {mac_out}/run.log)")

        def mac_alive():
            r = subprocess.run(["ssh", "-o", "ConnectTimeout=20", host, f"ps -p {pid} >/dev/null && echo up"],
                               capture_output=True, text=True, timeout=60)
            return "up" in r.stdout or r.returncode == 255  # an ssh hiccup is not the end

        deadline = time.monotonic() + a.wait
        sent_id = None
        steps = {}
        last_check = 0.0
        while time.monotonic() < deadline:
            if time.monotonic() - last_check > 60:
                last_check = time.monotonic()
                if not mac_alive():
                    break
            contacts = node.cli("contacts", check=False).get("contacts", [])
            phone = next((c for c in contacts if c.get("label") == PHONE), None)
            if phone and "joined" not in steps:
                steps["joined"] = now()
                log("the phone joined")
            if phone and sent_id is None:
                r = node.cli("send", PHONE, f"Hello from the computer {nonce}", check=False)
                sent_id = r.get("id")
                if sent_id:
                    steps["sent"] = now()
                    log(f"sent {sent_id}")
            if sent_id:
                hist = node.cli("history", PHONE, "--limit", "50", check=False).get("messages", [])
                if "reply" not in steps and any(m.get("direction") == "in" and m.get("text") == f"Reply from the iPhone {nonce}"
                                                for m in hist):
                    steps["reply"] = now()
                    log("the phone's reply arrived")
                mine = next((m for m in hist if m.get("id") == sent_id), None)
                if "read" not in steps and mine and mine.get("read_ms"):
                    steps["read"] = now()
                    log("the phone's read mark arrived")
                if mine and "delivered" not in steps and mine.get("status") == "delivered":
                    steps["delivered"] = now()
            time.sleep(3)
        # The test goes on (the PIN steps) after the messages: wait for it to end
        while time.monotonic() < deadline and mac_alive():
            time.sleep(20)
        res = subprocess.run(["ssh", host, f"tail -40 {mac_out}/run.log"], capture_output=True, text=True,
                             timeout=60).stdout
        print(res)
        passed = "** TEST SUCCEEDED **" in res or "Test Suite 'LiveM1UITests' passed" in res
        log(f"steps: {json.dumps(steps)}; UI test {'passed' if passed else 'FAILED'}")
        if a.shots:
            os.makedirs(a.shots, exist_ok=True)
            subprocess.run(["rsync", "-a", f"{host}:{mac_out}/", a.shots + "/", "--include", "*.png", "--include",
                            "run.log", "--include", "timing.log", "--exclude", "*"], timeout=300)
        ok = passed and all(k in steps for k in ("joined", "reply", "read"))
    finally:
        node.stop()
    log("M1 PROVEN" if ok else f"M1 not proven (antennad log: {node.log_path})")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

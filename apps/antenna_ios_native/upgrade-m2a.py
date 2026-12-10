#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""M2a (UPGRADE.md): the upgrade from the Flutter iPhone app to the native one, in a simulator on the build Mac, with
the real identity. This side is the computer: a fresh `antennad` with a link invite. The Mac's side
(upgrade-m2a-sim.sh run) lets the Flutter app make its node with a PIN, join, write and send a photo; this side
answers once the Flutter app's text arrived; then the native app is installed over the Flutter one and must open the
same node with the same PIN and show those messages. Exit code 0 only when both sides did their part.

  python3 apps/antenna_ios_native/upgrade-m2a.py [--bin <folder with antennad and antenna>] [--out <folder>]

Build the native app first on the Mac (upgrade-m2a-sim.sh build); LIVE_MAC_DIR and LIVE_MAC_HOST as in live-m1.py.
"""

import argparse
import importlib.util
import os
import secrets
import shlex
import subprocess
import sys
import tempfile
import time

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("live_m1", os.path.join(here, "live-m1.py"))
live = importlib.util.module_from_spec(spec)
spec.loader.exec_module(live)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default=os.environ.get("LIVE_BIN", os.path.join(here, "..", "..", "target", "debug")))
    ap.add_argument("--out", help="copy the screenshots, logs and listings here")
    ap.add_argument("--wait", type=int, default=7200)
    a = ap.parse_args()
    host = os.environ["LIVE_MAC_HOST"]
    mac_dir = os.environ["LIVE_MAC_DIR"]
    nonce = secrets.token_hex(4)
    root = tempfile.mkdtemp(prefix="antenna-core-m2a-")
    node = live.Node(a.bin, root)
    mac_out = f"{mac_dir}/build/m2a-{nonce}"
    steps = {}
    ok = False
    try:
        node.cli("init", password=True)
        node.cli("login", password=True)
        inv = node.cli("invite", "--detach", "--trust", "3", "--label", live.PHONE, "--ttl", f"{a.wait // 60 + 30}m",
                       password=True)
        q = shlex.quote
        remote = (f"cd {mac_dir} && mkdir -p {mac_out} && HEAVY_KIND=quiet HEAVY_PRIORITY=3 "
                  f"HEAVY_WHEN={q(os.environ.get('LIVE_HEAVY_WHEN', ''))} nohup {os.environ.get('LIVE_MAC_RUNNER', '')} "
                  f"./upgrade-m2a-sim.sh run {q(inv['link'])} {nonce} {mac_out} </dev/null >{mac_out}/run.log 2>&1 "
                  "& echo $!")
        pid = subprocess.run(["ssh", host, remote], capture_output=True, text=True, timeout=60).stdout.strip()
        live.log(f"nonce {nonce}; the Mac's side started (pid {pid}, {mac_out}/run.log)")

        def mac_alive():
            r = subprocess.run(["ssh", "-o", "ConnectTimeout=20", host, f"ps -p {pid} >/dev/null && echo up"],
                               capture_output=True, text=True, timeout=60)
            return "up" in r.stdout or r.returncode == 255

        deadline = time.monotonic() + a.wait
        last = 0.0
        while time.monotonic() < deadline:
            if time.monotonic() - last > 60:
                last = time.monotonic()
                if not mac_alive():
                    break
            contacts = node.cli("contacts", check=False).get("contacts", [])
            if "joined" not in steps and any(c.get("label") == live.PHONE for c in contacts):
                steps["joined"] = live.now()
                live.log("the Flutter app joined")
            if "joined" in steps and "answered" not in steps:
                hist = node.cli("history", live.PHONE, "--limit", "50", check=False).get("messages", [])
                if any(m.get("direction") == "in" and f"Before the upgrade, from the Flutter app {nonce}" in m.get("text", "")
                       for m in hist):
                    steps["flutter_text"] = live.now()
                    node.cli("send", live.PHONE, f"Answer from the computer {nonce}")
                    steps["answered"] = live.now()
                    live.log("the Flutter app's text arrived; answered")
            time.sleep(3)
        while time.monotonic() < deadline and mac_alive():
            time.sleep(20)
        res = subprocess.run(["ssh", host, f"tail -30 {mac_out}/run.log; grep antenna-upgrade {mac_out}/app.log; "
                              f"cat {mac_out}/listing.diff"], capture_output=True, text=True, timeout=60).stdout
        print(res)
        passed = "** TEST EXECUTE SUCCEEDED **" in res
        live.log(f"steps: {steps}; native over Flutter {'passed' if passed else 'FAILED'}")
        if a.out:
            os.makedirs(a.out, exist_ok=True)
            subprocess.run(["rsync", "-a", f"{host}:{mac_out}/", a.out + "/", "--include", "*.png", "--include", "*.txt",
                            "--include", "*.log", "--include", "*.diff", "--exclude", "*"], timeout=300)
        ok = passed and "answered" in steps
    finally:
        node.stop()
    live.log("M2a PROVEN" if ok else f"M2a not proven (antennad log: {node.log_path})")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()

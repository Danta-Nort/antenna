#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""A real three-party group call across two computers (D-210, docs/proposals/GROUP-CALLS-READY.md §9).

Three nodes in one group: Alice and Bob on this computer, a third on a Mac. Each takes part in the call with the
Antenna core in its own process, as on a phone (D-203): Alice and Bob through `sfu-check member` (pion; the frame
layout of the WebRTC SDK's cryptor, keys from the core), the Mac through `mac_member` (libwebrtc's real FrameCryptor,
keys from the core). The SFU (LiveKit) runs here on loopback; the Mac reaches it through an SSH tunnel (signalling and
ICE over TCP), so no port opens anywhere. Alice starts the call, Bob and the Mac join, everyone sends video; at
`--remove-at` Alice removes Bob from the group: the epoch moves, Alice and the Mac rekey and keep receiving each
other, Bob can decrypt none of the new frames. Every member also checks what the SFU forwarded for plaintext.

    python3 tools/groupcall-rig/rig.py --livekit <livekit-server> (--mac <ssh host> | --no-mac) [--mac-dir antenna-rig]
        [--seconds 70] [--remove-at 30]
        [--negative-control no-cryptor]

The third member can be an Android phone instead (D-210 on the phones): `--android <ssh host> --android-apk <apk>`
runs the app itself, built with integration_test/group_call_live_test.dart as its entry point, on a device or an
emulator attached to that host (tools/groupcall-rig/android_side.sh there, wrapped by --android-runner, e.g. a job
queue that boots the emulator). It makes its node through its own screens and joins the call through the app's own
group call path; `adb reverse` gives it the tunnel's ports. For a negative control, build the APK with the control in
it and pass `--negative-control no-cryptor`: the run must then fail.

`--ios <ssh host>` runs the app in an iPhone simulator on that Mac instead (tools/groupcall-rig/ios_side.sh, in
--ios-dir, the checkout with the core built by ios/build-core.sh aarch64-apple-ios-sim): the same test as the Android
phone's, built by `flutter test`, its camera a drawn pattern (the simulator has none), its SFU on the Mac's loopback.

`--ios <ssh host> --ios-native` makes that member the native iPhone app (apps/antenna_ios_native, D-235) instead:
tools/groupcall-rig/ios_native_side.sh runs its UITests/LiveGroupCallUITests in a fresh simulator through the app's
live-m1-sim.sh (under the Mac's simulator lock), and the app's own live hook (LiveGroupCall.swift) pairs, accepts the
group, sets the SFU and joins through the app's group call path, its camera a drawn pattern. --ios-dir then names the
folder that holds apps/antenna_ios_native (built with its live-m1-sim.sh build) and tools/groupcall-rig.

`--mac` and `--android` together make a call of four: the Mac's member and the Android app take part side by side,
and each must also decode the other (libwebrtc's cryptor on two platforms, each with keys its own core derived, the
Mac's H.264 and the phone's own encoder through one SFU). On one host the two sides run as one job inside the Android
runner, so neither waits in the host's queue for the other.

Here: target/debug/{antennad,antenna,libantenna_mobile.so} and the cgo build of tools/sfu-check (--sfu-check). On the
Mac, in --mac-dir: the same checkout built by rig/build.sh (target/debug, rig/mac_member) and rig/sfu-check (the
darwin build of sfu-check, without cgo: it is only the signalling bridge there). The Mac's side is one job of a few
minutes (--mac-runner wraps it, e.g. in a job queue): no window, no camera, no sound. Exit 0 only when every check passed; the numbers go to
<out>/summary.json.
"""

import argparse
import json
import os
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        p = s.getsockname()[1]
    # LiveKit takes the next two as well (TCP and UDP media)
    return p if p < 65000 else free_port()


def wait(what, f, timeout=120, every=0.5):
    t = time.time()
    while time.time() - t < timeout:
        v = f()
        if v:
            return v
        time.sleep(every)
    raise SystemExit(f"timeout: {what}")


class Node:
    """A node on this computer, through antennad and the CLI while the group is set up."""

    def __init__(self, root, name, bins):
        self.name, self.bins = name, bins
        self.dir = os.path.join(root, name)
        self.links = os.path.join(root, name + "-links")
        self.pw_file = os.path.join(root, name + ".pw")
        with open(self.pw_file, "w") as f:
            f.write(secrets.token_urlsafe(18))
        os.chmod(self.pw_file, 0o600)
        self.daemon = None

    @property
    def password(self):
        return open(self.pw_file).read()

    def start(self):
        self.log = open(self.dir + ".daemon.log", "w")
        self.daemon = subprocess.Popen(
            [self.bins["antennad"], "--data-dir", self.dir, "--links-dir", self.links, "--relay", "n0",
             "--allow-auto-confirm"], stdout=self.log, stderr=subprocess.STDOUT)
        wait(f"{self.name} up", lambda: self.cli("status", check=False).returncode == 0, 30, 0.2)
        self.cli("init", "--password-stdin", stdin=self.password)
        self.cli("login", "--password-stdin", stdin=self.password)

    def stop(self):
        if self.daemon and self.daemon.poll() is None:
            self.daemon.send_signal(signal.SIGTERM)
            try:
                self.daemon.wait(10)
            except subprocess.TimeoutExpired:
                self.daemon.kill()

    def cli(self, *args, stdin=None, check=True):
        r = subprocess.run([self.bins["antenna"], "--data-dir", self.dir, *args], input=stdin, text=True,
                           capture_output=True, timeout=120)
        if check and r.returncode != 0:
            raise SystemExit(f"{self.name}: antenna {' '.join(args[:3])}: {r.stdout[-400:]} {r.stderr[-400:]}")
        return r

    def json(self, *args, **kw):
        out = self.cli("--json", *args, **kw).stdout.strip().splitlines()
        return json.loads(out[-1]) if out else {}


def invite(a, label):
    """Starts an invite at a; returns the process and the link."""
    p = subprocess.Popen([a.bins["antenna"], "--data-dir", a.dir, "--json", "invite", "--kind", "code", "--trust", "3",
                          "--label", label, "--ttl", "5m", "--password-stdin", "--confirm"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    p.stdin.write(a.password + "\n")
    p.stdin.flush()
    for line in p.stdout:
        ev = json.loads(line)
        if ev.get("kind") == "invite_created":
            return p, ev["link"]
    raise SystemExit("no invite")


def sas_of(p):
    for line in p.stdout:
        ev = json.loads(line)
        if ev.get("kind") == "sas":
            return ev["code"]
    raise SystemExit("no code")


def pair_local(a, b, label):
    p, link = invite(a, label)
    j = subprocess.Popen([b.bins["antenna"], "--data-dir", b.dir, "--json", "join", link, "--trust", "3", "--label",
                          a.name, "--connect-timeout", "30s", "--no-wait", "--password-stdin"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    j.stdin.write(b.password + "\n")
    j.stdin.flush()
    code = sas_of(p)
    j.stdin.write(code + "\n")
    j.stdin.flush()
    if j.wait(120) != 0 or p.wait(120) != 0:
        raise SystemExit(f"pairing {a.name}–{b.name} failed")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--livekit", required=True)
    ap.add_argument("--sfu-check", default=os.path.join(REPO, "target", "sfu-check"))
    ap.add_argument("--mac", default="", help="the Mac's ssh host (not needed with --no-mac)")
    ap.add_argument("--mac-dir", default="antenna-rig", help="the checkout on the Mac, relative to its home")
    ap.add_argument("--mac-runner", default="", help="a command that wraps the Mac's side (a job queue there)")
    ap.add_argument("--seconds", type=int, default=70)
    ap.add_argument("--remove-at", type=int, default=30)
    ap.add_argument("--out", default="")
    ap.add_argument("--negative-control", default="", choices=["", "no-cryptor", "plaintext"])
    ap.add_argument("--no-mac", action="store_true",
                    help="the third member on this computer too (carol, through sfu-check): the harness without libwebrtc")
    ap.add_argument("--android", default="", help="the ssh host an Android device or emulator is attached to")
    ap.add_argument("--android-apk", default="", help="the app built with integration_test/group_call_live_test.dart")
    ap.add_argument("--android-dir", default="antenna-rig-android", help="the Android side's folder, relative to home")
    ap.add_argument("--android-runner", default="", help="a command that wraps the Android side (boots the emulator)")
    ap.add_argument("--ios", default="", help="the ssh host of a Mac to run the app in an iPhone simulator on")
    ap.add_argument("--ios-dir", default="antenna-rig", help="the checkout on that Mac, relative to its home")
    ap.add_argument("--ios-runner", default="", help="a command that wraps the iPhone side (a job queue there)")
    ap.add_argument("--ios-native", action="store_true",
                    help="with --ios: the native iPhone app (apps/antenna_ios_native) instead of the Flutter app")
    ap.add_argument("--target", default=os.path.join(REPO, "target"),
                    help="the cargo target folder with debug/{antennad,antenna,libantenna_mobile.so}")
    args = ap.parse_args()
    if args.android and not args.android_apk:
        ap.error("--android needs --android-apk")
    if args.no_mac and (args.mac or args.android or args.ios):
        ap.error("--no-mac runs every member here: no --mac, --android or --ios with it")
    if not args.no_mac and not args.mac and not args.android and not args.ios:
        ap.error("--mac <ssh host>, --android <ssh host>, --ios <ssh host> (or two of them) or --no-mac")
    # The members elsewhere: the Mac's mac_member, the Android app and the iPhone app, one of them or two (four members
    # then)
    remotes = []
    if args.mac:
        remotes.append({"name": "mac", "host": args.mac, "run": f"{args.mac_dir}/rig/run", "runner": args.mac_runner})
    if args.android:
        remotes.append({"name": "android", "host": args.android, "run": f"{args.android_dir}/run",
                        "runner": args.android_runner})
    if args.ios:
        remotes.append({"name": "iphone", "host": args.ios, "run": f"{args.ios_dir}/rig/run-ios",
                        "runner": args.ios_runner})
    if len(remotes) > 2:
        ap.error("at most two members elsewhere: the SFU's room takes four")
    bins = {k: os.path.join(args.target, "debug", k) for k in ("antennad", "antenna")}
    lib = os.path.join(args.target, "debug", "libantenna_mobile.so")
    if not os.path.exists(lib):
        lib = os.path.join(args.target, "debug", "deps", "libantenna_mobile.so")
    root = tempfile.mkdtemp(prefix="gcrig-")
    out = args.out or root
    os.makedirs(out, exist_ok=True)
    ssh = lambda host, cmd, **kw: subprocess.run(["ssh", "-o", "ConnectTimeout=20", host, cmd], text=True,
                                                 capture_output=True, timeout=kw.get("timeout", 60))
    on = lambda r, cmd, **kw: ssh(r["host"], cmd, **kw)
    has = lambda r, name: on(r, f"test -e ~/{r['run']}/{name}").returncode == 0

    def put(r, name, content):
        # Written whole, then renamed: the other side waits for the name and reads it at once
        subprocess.run(["ssh", r["host"], f"umask 077; cat > ~/{r['run']}/{name}.part && mv ~/{r['run']}/{name}.part "
                        f"~/{r['run']}/{name}"], input=content, text=True, check=True)
    procs = []
    nodes = []
    jobs = {}
    try:
        # The clip every member on this side sends: VP8 from a test pattern
        ivf = os.path.join(root, "clip.ivf")
        subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=30",
                        "-frames:v", "90", "-c:v", "libvpx", "-b:v", "400k", "-g", "30", "-auto-alt-ref", "0", ivf],
                       check=True)

        # The SFU, on loopback only
        port = free_port()
        secret = secrets.token_hex(24)
        sfu_secret = os.path.join(root, "sfu-secret")
        with open(sfu_secret, "w") as f:
            f.write(secret)
        os.chmod(sfu_secret, 0o600)
        cfg = os.path.join(root, "livekit.yaml")
        with open(cfg, "w") as f:
            f.write(f"port: {port}\nbind_addresses: [\"127.0.0.1\"]\nrtc:\n  udp_port: {port + 2}\n"
                    f"  tcp_port: {port + 1}\n  use_external_ip: false\n  node_ip: 127.0.0.1\n"
                    f"  enable_loopback_candidate: true\n  interfaces:\n    includes: [\"lo\"]\n"
                    f"keys:\n  APIrig: {secret}\nroom:\n  auto_create: true\n  max_participants: 4\n"
                    f"logging:\n  level: warn\n")
        lk = subprocess.Popen([args.livekit, "--config", cfg], stdout=open(os.path.join(root, "livekit.log"), "w"),
                              stderr=subprocess.STDOUT)
        procs.append(lk)
        thirds = ["carol"] if args.no_mac else [r["name"] for r in remotes]
        # The other computers reach it through a tunnel each (one per host): signalling and ICE over TCP
        for host in dict.fromkeys(r["host"] for r in remotes):
            procs.append(subprocess.Popen(["ssh", "-N", "-o", "ExitOnForwardFailure=yes", "-R",
                                           f"{port}:127.0.0.1:{port}", "-R", f"{port + 1}:127.0.0.1:{port + 1}", host]))
        for r in remotes:
            on(r, f"rm -rf ~/{r['run']} && mkdir -p ~/{r['run']}")
            if r["name"] == "android":
                # The app and its side go to the host the device is attached to; the control, if any, is in the APK
                for src, name in ((args.android_apk, "app.apk"), (os.path.join(HERE, "android_side.sh"), "android_side.sh")):
                    subprocess.run(["scp", "-q", src, f"{r['host']}:{r['run']}/{name}"], check=True)
        # One job per host (in its job queue when a runner names one): with both on one Mac, the Android runner boots
        # the emulator and the two sides run side by side inside it, so neither waits in the queue for the other
        for r in remotes:
            jobs.setdefault(r["host"], []).append(r)
        for host, rs in jobs.items():
            runner = next((x["runner"] for x in rs if x["name"] in ("android", "iphone") and x["runner"]), "") or \
                next((x["runner"] for x in rs if x["runner"]), "")
            cmds = [cmd_of(r, args, port) for r in rs]
            inner = cmds[0] if len(cmds) == 1 else " & ".join(f"({c})" for c in cmds) + " & wait"
            job = f"~/{rs[0]['run']}.job"
            ssh(host, f"nohup env {runner} bash -c {shlex.quote(inner)} </dev/null >~/{rs[0]['run']}.out 2>&1 & "
                      f"echo $! >{job}; disown")

        alice, bob = Node(root, "alice", bins), Node(root, "bob", bins)
        nodes = [alice, bob]
        carol = None
        if args.no_mac:
            carol = Node(root, "carol", bins)
            nodes.append(carol)
        for n in nodes:
            n.start()
        pair_local(alice, bob, "bob")
        print("alice–bob paired", flush=True)
        if carol:
            pair_local(alice, carol, "carol")
            print("alice–carol paired", flush=True)
        for r in remotes:
            # A phone's side may wait in its host's job queue, boot an emulator or a simulator and build the app first
            wait(f"the {r['name']}'s node", lambda: has(r, "ready"), 5400 if args.android or args.ios else 900, 3)
        for r in remotes:
            p, link = invite(alice, r["name"])
            put(r, "link", link)
            code = sas_of(p)
            put(r, "sas", code + "\n")
            if p.wait(120) != 0:
                raise SystemExit(f"pairing alice–{r['name']} failed")
            print(f"alice–{r['name']} paired", flush=True)
        # A phone's side may have waited longer than an owner session lasts (15 minutes after the last command)
        for n in nodes:
            n.cli("login", "--password-stdin", stdin=n.password)

        g = alice.json("group", "create", "Rig")
        gid = g["group_id"]
        for label in ["bob"] + thirds:
            wait(f"invite {label}", lambda: alice.cli("--json", "group", "invite", gid, label, check=False).returncode == 0,
                 120, 1)
        for r in remotes:
            put(r, "gid", gid)
        for n in nodes[1:]:
            wait(f"{n.name} invited", lambda: any(x["group_id"] == gid and x["status"] == "invited"
                                                  for x in n.json("group", "list").get("groups", [])), 120, 1)
            n.cli("--json", "group", "accept", gid)
        size = 2 + len(thirds)
        wait(f"{size} members", lambda: len(next(x for x in alice.json("group", "list")["groups"]
                                               if x["group_id"] == gid)["members"]) == size, 180, 1)
        members = next(x for x in alice.json("group", "list")["groups"] if x["group_id"] == gid)["members"]
        bob_member = next(m["member_id"] for m in members if m.get("contact") == "bob")
        for n in nodes:
            n.cli("--json", "group", "call-server", "--url", "wss://sfu.example.com", "--key", "APIrig",
                  "--secret-file", sfu_secret)
        for r in remotes:
            put(r, "sfu-secret", secret)
        for r in remotes:
            wait(f"the {r['name']} in the group", lambda: has(r, "joined"), 300, 2)
        print(f"the group of {size} is set up", flush=True)

        # The nodes stop; the members open their folders with the core in their own processes
        for n in nodes:
            n.stop()
        for r in remotes:
            # The Android phone's node keeps running in the app, as on a phone: it joins when Alice's call rings
            if r["name"] == "mac":
                on(r, f"touch ~/{r['run']}/go-member")
                wait("the Mac's member ready",
                     lambda: "READY" in on(r, f"cat ~/{r['run']}/member.log 2>/dev/null").stdout, 180, 1)
        t_start = time.time()
        member = lambda n, extra: subprocess.Popen(
            [args.sfu_check, "member", "--core", lib, "--data-dir", n.dir, "--links-dir", n.links, "--password-file",
             n.pw_file, "--group", "Rig", "--sfu", f"ws://127.0.0.1:{port}", "--ivf", ivf, "--name", n.name,
             "--seconds", f"{args.seconds}s", "--out", os.path.join(out, n.name + ".json"), *extra],
            stdout=open(os.path.join(out, n.name + ".out"), "w"), stderr=subprocess.STDOUT)
        a = member(alice, ["--start", "--remove", bob_member[:16], "--remove-at", f"{args.remove_at}s"]
                   + (["--negative-control-plaintext"] if args.negative_control == "plaintext" else []))
        time.sleep(1)
        b = member(bob, [])
        c = member(carol, []) if carol else None
        procs += [x for x in (a, b, c) if x]
        a.wait(args.seconds + 120)
        b.wait(60)
        if c:
            c.wait(60)
        for r in remotes:
            wait(f"the {r['name']}'s member done", lambda: has(r, "done"), 360, 3)
            files = {
                "android": (("android.json", "android.json"), ("side.log", "android-side.log"),
                            ("flutter.txt", "android.log")),
                "iphone": ((("iphone.json", "iphone.json"), ("side.log", "iphone-side.log"), ("sim.log", "iphone.log"),
                            ("sim/timing.log", "iphone-app.log"), ("sim/live-group-call.png", "iphone-call.png"))
                           if args.ios_native else
                           (("iphone.json", "iphone.json"), ("side.log", "iphone-side.log"), ("flutter.txt", "iphone.log"),
                            ("app.log", "iphone-app.log"))),
                "mac": (("mac.json", "mac.json"), ("member.log", "mac-member.log"), ("side.log", "mac-side.log")),
            }[r["name"]]
            for f, to in files:
                subprocess.run(["scp", "-q", f"{r['host']}:{r['run']}/{f}", os.path.join(out, to)], check=False)
        return summarize(out, args, time.time() - t_start, thirds)
    finally:
        for p in procs:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(10)
                except subprocess.TimeoutExpired:
                    p.kill()
        for n in nodes:
            n.stop()
        for r in remotes:
            # A run that ends early must not leave its job behind: a job still waiting in the host's queue would start
            # later with nobody on this side. The sides stop at `cancel`; a job not yet started is taken off the queue
            # by its PID (only while that PID is still this run's job)
            on(r, f"test -d ~/{r['run']} && touch ~/{r['run']}/cancel; true")
            if r["name"] == "mac":
                on(r, f"test -e ~/{r['run']}/daemon.pid && kill $(cat ~/{r['run']}/daemon.pid) 2>/dev/null; true")
        for rs in jobs.values():
            job, run = f"~/{rs[0]['run']}.job", rs[0]["run"]
            ssh(rs[0]["host"], f"p=$(cat {job} 2>/dev/null) && ps -p \"$p\" -o command= | grep -qF {shlex.quote(run)} && "
                               f"kill \"$p\"; rm -f {job}; true")
        if not os.environ.get("KEEP"):
            shutil.rmtree(root, ignore_errors=True)


def cmd_of(r, args, port):
    """The shell command of one side, run in its host's job."""
    if r["name"] == "android":
        return f"cd ~/{r['run']} && bash android_side.sh $HOME/{r['run']} {port} {args.seconds + 60}"
    if r["name"] == "iphone" and args.ios_native:
        return (f"cd ~/{args.ios_dir} && bash tools/groupcall-rig/ios_native_side.sh $HOME/{args.ios_dir}/apps/antenna_ios_native "
                f"$HOME/{r['run']} {port} {args.seconds + 60}")
    if r["name"] == "iphone":
        return (f"cd ~/{args.ios_dir} && bash tools/groupcall-rig/ios_side.sh $HOME/{args.ios_dir} $HOME/{r['run']} "
                f"{port} {args.seconds + 60}")
    return (f"cd ~/{args.mac_dir} && bash tools/groupcall-rig/mac_side.sh $HOME/{args.mac_dir} $HOME/{r['run']} "
            f"{port} {args.seconds} {args.negative_control}").rstrip()


def after_removal(B, sender, others):
    """Frames Bob decrypted under a key index of no epoch he held (the epochs after his removal), and frames he had
    no key for. Frames still under his last epoch's index were sent before the others switched: they are the overlap
    GROUP-CALLS-READY §3 allows, not a leak."""
    mine = {e % 16 for e in (B.get("epochs") or [])}
    new = sum(n for w in others for i, n in (sender(B, w).get("decrypted_by_key_index") or {}).items()
              if int(i) not in mine)
    nokey = sum(sender(B, w).get("no_key", 0) for w in others)
    return new, nokey


def summarize(out, args, elapsed, thirds=("mac",)):
    thirds = list(thirds)
    load = lambda n: json.load(open(os.path.join(out, n + ".json"))) if os.path.exists(os.path.join(out, n + ".json")) else {}
    A, B = load("alice"), load("bob")
    R = {t: load(t) for t in thirds}
    ids = {"alice": A.get("identity"), "bob": B.get("identity"), **{t: R[t].get("identity") for t in thirds}}
    if thirds == ["carol"]:
        # The third member is a pion member too: its report has the same shape as Alice's
        return summarize_pion(out, args, elapsed, A, B, R["carol"])
    sender = lambda rep, who: (rep.get("senders") or {}).get(ids[who]) or {}
    checks = []

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})

    nc = bool(args.negative_control)
    for rep, me in ((A, "alice"), (B, "bob")):
        for who in ["alice", "bob"] + thirds:
            if who == me:
                continue
            s = sender(rep, who)
            check(f"{me} decrypts {who}", s.get("decrypted", 0) > 0, f"{s.get('decrypted', 0)} of {s.get('frames', 0)}")
            check(f"{me}: no plaintext from {who} in what the SFU forwarded",
                  s.get("raw_plaintext", 1) == 0 and s.get("plaintext_snippet_in_raw", 1) == 0
                  and s.get("raw_without_cryptor_trailer", 1) == 0,
                  f"marker {s.get('raw_plaintext')}, snippet {s.get('plaintext_snippet_in_raw')}, "
                  f"unencrypted {s.get('raw_without_cryptor_trailer')}")
    for t in thirds:
        s = sender(A, t)
        if t == "mac":
            check("the Mac's H.264 frames (libwebrtc's cryptor, keys from its core) decrypt here to H.264 slices",
                  s.get("decrypted_valid_h264", 0) > 0 and s.get("decrypted_valid_h264", 0) == s.get("decrypted", 0),
                  f"{s.get('decrypted_valid_h264', 0)} slices of {s.get('decrypted', 0)} decrypted, "
                  f"{s.get('frames', 0)} received")
        else:
            check(f"the {t}'s frames (its app's cryptor, keys from its core) decrypt here",
                  s.get("decrypted", 0) > 0, f"{s.get('decrypted', 0)} of {s.get('frames', 0)} received")
    # What each member elsewhere decodes: Alice, Bob and, with two of them, each other (libwebrtc on two platforms,
    # each decrypting with keys its own core derived)
    got = lambda t, who: (R[t].get("senders") or {}).get(ids[who]) or {}
    for t in thirds:
        for who in ["alice", "bob"] + [x for x in thirds if x != t]:
            check(f"the {t} decodes {who} (decrypted by its cryptor)", got(t, who).get("decoded", 0) > 0,
                  f"{got(t, who).get('decoded', 0)} frames")
    # The removal: a new epoch, everyone left rekeyed and kept receiving, Bob decrypted nothing new
    epochs_a = A.get("epochs", [])
    check(f"a new epoch after the removal, at Alice and at the {' and the '.join(thirds)}",
          len(epochs_a) >= 2 and all(len(R[t].get("epochs", [])) >= 2 for t in thirds),
          f"alice {epochs_a}, " + ", ".join(f"{t} {R[t].get('epochs', [])}" for t in thirds))
    gaps = {}
    for t in thirds:
        g = sender(A, t).get("first_ok_after_epoch_ms", 0)
        gaps[f"alice<-{t}"] = g
        check(f"Alice decrypts the {t}'s frames of the new epoch", g > 0, f"{g} ms after the epoch event")
        for who in ["alice"] + [x for x in thirds if x != t]:
            g = got(t, who).get("first_decoded_after_epoch_ms", 0)
            gaps[f"{t}<-{who} (1 s polls)"] = g
            check(f"the {t} decodes {who}'s frames after the epoch moved", g > 0, f"within {g} ms (1 s polls)")
    check("Bob is out", B.get("left_at_ms", 0) > 0, f"left at {B.get('left_at_ms')} ms")
    for t in thirds:
        mb = got(t, "bob")
        frozen = mb.get("decoded_3s_after_epoch")
        check(f"the {t} decodes nothing of Bob's once the previous epoch is dropped (2 s)",
              frozen is not None and mb.get("decoded", 0) - frozen <= 2,
              f"{frozen} decoded 3 s after the epoch, {mb.get('decoded')} at the end")
    new, nokey = after_removal(B, sender, ["alice"] + thirds)
    late = sum(sender(B, w).get("decrypted_after_left", 0) for w in ["alice"] + thirds)
    check("Bob decrypts none of the new epoch's frames", B.get("left_at_ms", 0) > 0 and new == 0 and nokey > 0,
          f"new-epoch frames decrypted {new}, without a key {nokey}, old-epoch stragglers after leaving {late}")
    failed = [c for c in checks if not c["ok"]]
    summary = {
        "elapsed_s": round(elapsed, 1),
        "join_ms": {"alice": A.get("join_ms"), "bob": B.get("join_ms"), **{t: R[t].get("join_ms") for t in thirds}},
        "first_frame_ms": {f"{me}<-{w}": sender(rep, w).get("first_ok_ms") for rep, me in ((A, "alice"), (B, "bob"))
                           for w in ["alice", "bob"] + thirds if w != me},
        "removed_at_ms": A.get("removed_at_ms"),
        "rekey_gap_ms": gaps,
        **{f"{t}_decoded": {w: got(t, w).get("decoded") for w in ["alice", "bob"] + thirds if w != t} for t in thirds},
        **{f"{t}_cryptor_states": R[t].get("cryptor_states", [])[:20] for t in thirds},
        **{f"{t}_errors": R[t].get("errors", []) for t in thirds},
        "checks": checks,
        "negative_control": args.negative_control,
    }
    with open(os.path.join(out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2)
    print(json.dumps(summary, indent=2))
    if nc:
        # The control must fail where the controlled member's frames are concerned
        print("NEGATIVE CONTROL:", "FAILED AS EXPECTED" if failed else "DID NOT FAIL", [c["check"] for c in failed])
        return 0 if failed else 1
    print(f"PASS ({len(checks)} checks)" if not failed else f"FAIL: {[c['check'] for c in failed]}")
    return 0 if not failed else 1


def summarize_pion(out, args, elapsed, A, B, C):
    ids = {"alice": A.get("identity"), "bob": B.get("identity"), "carol": C.get("identity")}
    sender = lambda rep, who: (rep.get("senders") or {}).get(ids[who]) or {}
    checks = []
    for rep, me in ((A, "alice"), (B, "bob"), (C, "carol")):
        for who in ids:
            if who == me:
                continue
            s = sender(rep, who)
            checks.append({"check": f"{me} decrypts {who}", "ok": s.get("decrypted_with_marker", 0) > 0,
                           "detail": f"{s.get('decrypted', 0)} of {s.get('frames', 0)}"})
            checks.append({"check": f"{me}: no plaintext from {who} forwarded",
                           "ok": s.get("raw_plaintext", 1) == 0 and s.get("plaintext_snippet_in_raw", 1) == 0
                           and s.get("raw_without_cryptor_trailer", 1) == 0, "detail": ""})
    gap = sender(A, "carol").get("first_ok_after_epoch_ms", 0)
    checks.append({"check": "alice decrypts carol's new epoch", "ok": gap > 0, "detail": f"{gap} ms"})
    gap2 = sender(C, "alice").get("first_ok_after_epoch_ms", 0)
    checks.append({"check": "carol decrypts alice's new epoch", "ok": gap2 > 0, "detail": f"{gap2} ms"})
    new, nokey = after_removal(B, sender, ("alice", "carol"))
    late = sum(sender(B, w).get("decrypted_after_left", 0) for w in ("alice", "carol"))
    checks.append({"check": "bob decrypts none of the new epoch's frames",
                   "ok": B.get("left_at_ms", 0) > 0 and new == 0 and nokey > 0,
                   "detail": f"new-epoch frames decrypted {new}, without a key {nokey}, "
                             f"old-epoch stragglers after leaving {late}"})
    failed = [c for c in checks if not c["ok"]]
    if args.negative_control:
        with open(os.path.join(out, "summary.json"), "w") as f:
            json.dump({"checks": checks, "negative_control": args.negative_control}, f, indent=2)
        print("NEGATIVE CONTROL:", "FAILED AS EXPECTED" if failed else "DID NOT FAIL", [c["check"] for c in failed])
        return 0 if failed else 1
    summary = {"elapsed_s": round(elapsed, 1), "join_ms": {k: r.get("join_ms") for k, r in
                                                          (("alice", A), ("bob", B), ("carol", C))},
               "removed_at_ms": A.get("removed_at_ms"), "rekey_gap_ms": {"alice<-carol": gap, "carol<-alice": gap2},
               "checks": checks}
    with open(os.path.join(out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2)
    print(json.dumps(summary, indent=2))
    print("PASS" if not failed else f"FAIL: {[c['check'] for c in failed]}")
    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())

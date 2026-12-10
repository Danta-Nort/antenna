#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""The computer's side of the phone app's live test (integration_test/phone_live_test.dart).

Starts a fresh `antennad` in a temporary folder, creates its node and an invite, starts the phone test with the link,
reads the verification code from this node once the phone has connected and hands it to the test (as a person reads
it off the screen), confirms the link as the owner, waits for the phone's message and answers it, waits for the
phone's photo to arrive here checked, and sends a photo back; then the camera's HEIC photo and HEVC HDR video go
each way and must arrive bit-identical (SHA-256 here, bytes on the phone). The test passes only if the answer and the
photo show in the phone app's conversation and every media file arrived unchanged.

With --mac or --local it is also the release smoke of the conversation's look (phone_live_test.dart, "the release
smoke"): two short texts each way (sides, delivery marks, the other side's fill), a long text whole and a very long one
cut with "Read more" that opens in its bubble, two photos and a voice note from here as one group, the phone's own two
photos and voice note through its send review, and the photo viewer mid-swipe. The phone asks for each of this side's
turns with a step file next to the code file. With --shots <folder> the phone's screens at each of these moments are
saved there as PNGs (on a simulator `simctl io screenshot` takes them, ios/live-sim.sh) for a person to look at.

  # Linux, both nodes on this computer (through the relay), the core as a shared library (no Mac needed):
  python3 integration_test/live_peer.py --local
  # An iPhone simulator on a Mac against a node on this computer, over the internet (ios/live-sim.sh there);
  # LIVE_MAC_CMD runs a shell line on the Mac (default `ssh mac`), LIVE_MAC_RUNNER optionally wraps the simulator job:
  python3 integration_test/live_peer.py --mac [--mac-dir '~/Projects/antenna-ios'] [--shots <folder>]
  # A call instead (integration_test/call_live_test.dart, D-157): the simulator calls this node through the relay and
  # `calls-check peer` answers here; LIVE_DEFINES_FILE names the relay grant's defines file on the Mac:
  python3 integration_test/live_peer.py --mac --call --calls-check <calls-check binary>
  (LIVE_DEVICE and LIVE_RUNTIME pick the simulator, as in ios/live-sim.sh: iPhone-Duo and iOS-27-1; LIVE_LANG=ru
  shows the phone app in Russian)
  # An Android emulator already running on a Mac (adb reaches it there) against a node on this computer, over the
  # internet: the test APK (android/live-emu.sh says how to build it), the script and the camera's files are copied
  # to a folder on the Mac (LIVE_MAC_HOST for scp, default `mac`; LIVE_ANDROID_ENV a file the script sources there):
  python3 integration_test/live_peer.py --android --apk build/app/outputs/flutter-apk/app-debug.apk
  # A call from that emulator (calls on Android): the APK built with -t integration_test/call_live_test.dart; a TURN
  # relay of the test's own runs here on loopback with a secret made for the run, the emulator reaches it over TCP
  # through `ssh -R` to the Mac, and the phone calls through it (relay candidates only):
  python3 integration_test/live_peer.py --android --call --apk <APK> --calls-check <binary>
  # The Mac's side through a queue (LIVE_MAC_RUNNER, e.g. a job runner that waits its turn): LIVE_CONNECT_WAIT is how
  # long this side waits for the phone to connect, in seconds (600 by default); a LIVE_MAC_CMD with a time limit of its
  # own must allow for the wait too, or the Mac's job is cut off while it still waits in the queue

Run from apps/antenna_desktop. The binaries default to <repository>/target/debug (`cargo build -p antennad -p
antenna-cli -p antenna-mobile`). Exit code 0 only when the phone test passed and this side saw every step.
"""

import argparse
import base64
import hashlib
import json
import os
import secrets
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib

APP_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO = os.path.dirname(os.path.dirname(APP_DIR))
PASSWORD = "password-of-the-computer-123"
PHONE_LABEL = "phone"
TEST = "integration_test/phone_live_test.dart"
# A phone behind a queue (LIVE_MAC_RUNNER on a busy Mac) starts later: how long to wait for it to connect, in seconds;
# the invite lives a quarter of an hour longer
CONNECT_WAIT = int(os.environ.get("LIVE_CONNECT_WAIT", "600"))
# The camera's photo and video sent each way (D-159).
MEDIA = os.path.join(REPO, "crates", "antenna-files", "tests", "corpus", "media")
# Variables of the person's own session that would point the CLI at another daemon (crates/antenna-cli tests,
# SESSION_ENV).
SESSION_ENV = ("ANTENNA_DATA_DIR", "X_DATA_DIR", "ANTENNA_SOCKET", "X_SOCKET", "ANTENNA_LINKS_DIR", "X_LINKS_DIR",
               "ANTENNA_AGENT_TOKEN", "ANTENNA_AGENT_TOKEN_FILE", "X_AGENT_TOKEN")


def log(msg):
    print(f"live_peer: {msg}", flush=True)


class Node:
    """A test daemon and the owner CLI against it."""

    def __init__(self, antennad, antenna, root, local):
        self.antenna = antenna
        self.dir = os.path.join(root, "node")
        self.env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV}
        args = [antennad, "--data-dir", self.dir, "--links-dir", os.path.join(root, "links")]
        # The relay on Linux too: a link invite needs one (the joiner waits on the relay until it is added)
        args += ["--relay", "n0"]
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
        """`antenna --json <args>`; the last JSON line of its output."""
        out = subprocess.run([self.antenna, "--data-dir", self.dir, "--json", *args,
                              *(["--password-stdin"] if password else [])],
                             input=f"{PASSWORD}\n" if password else "", capture_output=True, text=True,
                             env=self.env, timeout=120)
        lines = [ln for ln in out.stdout.splitlines() if ln.startswith("{")]
        v = json.loads(lines[-1]) if lines else {}
        if check and out.returncode != 0:
            raise SystemExit(f"antenna {' '.join(args)}: exit {out.returncode}: {out.stdout} {out.stderr}")
        return v, out

    def invite(self, invite_id):
        v, _ = self.cli("pairing", "--reveal", password=True)
        return next((i for i in v.get("invites", []) if i.get("id") == invite_id), None)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(15)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def png(w, h, seed):
    """A small RGB PNG (the computer's photo for the phone)."""
    rows = b"".join(b"\x00" + bytes(v for x in range(w) for v in ((x * 8 + seed) % 256, (y * 10) % 256,
                                                                 ((x + y) * 4 + seed) % 256)) for y in range(h))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def phone_file(node, nonce):
    """The phone's photo as this node lists it, once it is checked (or `None`)."""
    v, _ = node.cli("files", "pending", "--contact", PHONE_LABEL, "--all", check=False)
    for f in v.get("files", []):
        if f"phone-{nonce}" in f.get("name", "") and f.get("state") in ("checked", "accepted"):
            return f
    return None


def named_file(node, name, states=("checked", "accepted")):
    """The phone's file of this name as this node lists it, once it is in one of `states` (or `None`)."""
    v, _ = node.cli("files", "pending", "--contact", PHONE_LABEL, "--all", check=False)
    for f in v.get("files", []):
        if f.get("name") == name and f.get("state") in states:
            return f
    return None


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def voice_note(path):
    """A 3 s voice note as the iPhone records one: AAC in an MPEG-4 audio file (audio/mp4). FFMPEG names ffmpeg."""
    r = subprocess.run([os.environ.get("FFMPEG", "ffmpeg"), "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                        "sine=frequency=330:duration=3", "-c:a", "aac", "-b:a", "48k", path], capture_output=True)
    if r.returncode != 0 or not os.path.exists(path):
        raise SystemExit(f"ffmpeg did not make the voice note: {r.stderr.decode(errors='replace')}")


# The release smoke's texts: short ones each way (long ones hide a side that is wrong), a long one the phone shows
# whole, and a very long one past "Read more" (lib/ui/chat/bubble_text.dart: readMoreAfter = 4,096 characters).
SMOKE_MINE = ("Hi! Are you home?", "Bringing the photos")
SMOKE_THEIRS = ("Yes, come in", "Great, thanks!")


def long_text(lines, tag):
    return "\n".join(f"{tag} {i}: the release notes the owner reads in a chat, long enough to wrap on a phone."
                     for i in range(1, lines + 1))


SMOKE_LONG = long_text(22, "Point")      # about 2,000 characters
SMOKE_VERY_LONG = long_text(56, "Line")  # about 5,000 characters
PHOTOS = [os.path.join(APP_DIR, "test", "goldens", "assets", n) for n in ("photo_wide.jpg", "photo_square.jpg")]


def smoke(node, test, step, put_file, root):
    """This side of the release smoke, each turn when the phone asks for it (`step`)."""
    def history():
        return node.cli("history", PHONE_LABEL, "--limit", "200", check=False)[1].stdout

    wait("the phone's two short texts", lambda: all(m in history() for m in SMOKE_MINE), test)
    for text in SMOKE_THEIRS:
        node.cli("send", PHONE_LABEL, text)
    log("smoke A: two short answers sent")
    step("B")
    for text in (SMOKE_LONG, SMOKE_VERY_LONG):
        node.cli("send", PHONE_LABEL, text)
    log(f"smoke B: texts of {len(SMOKE_LONG)} and {len(SMOKE_VERY_LONG)} characters sent")
    step("D")
    voice = os.path.join(root, "voice.m4a")
    voice_note(voice)
    # The phone's own voice note for its send review (the simulator records no microphone in a test)
    with open(voice, "rb") as f:
        put_file("voice-phone.m4a", f.read())
    for i, src in enumerate(PHOTOS):
        p = os.path.join(root, f"album-{i + 1}.jpg")
        shutil.copyfile(src, p)
        node.cli("share", PHONE_LABEL, p)
    node.cli("share", PHONE_LABEL, voice)
    log("smoke D: two photos and a voice note sent")
    step("done")
    log("smoke: the phone is through")


def wait(what, cond, test, timeout=600):
    t = time.monotonic()
    while True:
        v = cond()
        if v:
            return v
        if test.poll() is not None:
            raise SystemExit(f"the phone test ended (exit {test.returncode}) before: {what}")
        if time.monotonic() - t > timeout:
            raise SystemExit(f"timeout: {what}")
        time.sleep(0.5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    where = ap.add_mutually_exclusive_group(required=True)
    where.add_argument("--local", action="store_true", help="the phone app on Linux, both nodes on this computer")
    where.add_argument("--mac", action="store_true", help="the phone app in an iPhone simulator on a Mac (LIVE_MAC_CMD)")
    where.add_argument("--android", action="store_true",
                       help="the phone app on an Android emulator a Mac runs (LIVE_MAC_CMD, android/live-emu.sh)")
    ap.add_argument("--mac-dir", default="~/Projects/antenna-ios", help="the checkout on the Mac (default: %(default)s)")
    ap.add_argument("--apk", help="--android: the test APK (copied to the Mac)")
    ap.add_argument("--apk-on-mac", help="--android: the test APK's name in --mac-scratch, already copied there")
    ap.add_argument("--mac-scratch", default="~/Projects/antenna-android-live.noindex",
                    help="--android: the folder on the Mac for the APK, the script and the media (default: %(default)s)")
    ap.add_argument("--call", action="store_true",
                    help="--mac or --android: the call test; this node answers with calls-check peer")
    ap.add_argument("--calls-check", help="--call: the calls-check binary (tools/calls-check)")
    ap.add_argument("--shots", help="--mac or --local: save the phone's screens of the release smoke here")
    ap.add_argument("--bin", default=os.path.join(REPO, "target", "debug"), help="antennad, antenna, the core library")
    a = ap.parse_args()

    antennad, antenna = os.path.join(a.bin, "antennad"), os.path.join(a.bin, "antenna")
    lib = os.path.join(a.bin, "libantenna_mobile.so")
    if a.call and (not (a.mac or a.android) or not a.calls_check or not os.path.exists(a.calls_check)):
        raise SystemExit("--call goes with --mac or --android and --calls-check <the calls-check binary>")
    for p in (antennad, antenna) + ((lib,) if a.local else ()):
        if not os.path.exists(p):
            raise SystemExit(f"missing {p}: cargo build -p antennad -p antenna-cli -p antenna-mobile")

    root = tempfile.mkdtemp(prefix="antenna-live-peer-")

    def get_shots():
        pass

    nonce = secrets.token_hex(6)
    node = Node(antennad, antenna, root, a.local)
    test = None
    turn = None
    tunnel = None
    stop_mac_job = None
    ok = False
    try:
        node.cli("init", password=True)
        node.cli("login", password=True)
        ttl = f"{max(45, CONNECT_WAIT // 60 + 15)}m"
        inv, _ = node.cli("invite", "--detach", "--trust", "3", "--label", PHONE_LABEL, "--ttl", ttl, password=True)
        invite_id, link = inv["id"], inv["link"]
        log(f"invite {invite_id}, nonce {nonce}")

        if a.local:
            code_file = os.path.join(root, "code")
            defines = {"ANTENNA_LIVE_INVITE": link, "ANTENNA_LIVE_CODE_FILE": code_file, "ANTENNA_LIVE_NONCE": nonce,
                       "ANTENNA_MOBILE_LIB": lib, "ANTENNA_LIVE_MEDIA": MEDIA,
                       "ANTENNA_LIVE_SMOKE": "true", "ANTENNA_LIVE_SHOTS": "true" if a.shots else "",
                       "ANTENNA_LIVE_LANG": os.environ.get("LIVE_LANG", "")}
            flutter = os.path.expanduser("~/flutter/bin/flutter")
            cmd = ["xvfb-run", "-a", "nice", "-n", "10", flutter, "test", TEST, "-d", "linux",
                   *[f"--dart-define={k}={v}" for k, v in defines.items()]]
            test = subprocess.Popen(cmd, cwd=APP_DIR, env=node.env)

            def put_code(code):
                with open(code_file + ".part", "w") as f:
                    f.write(code)
                os.replace(code_file + ".part", code_file)

            def has_step(name):
                return os.path.exists(os.path.join(root, f"step-{name}"))

            def put_file(name, data):
                with open(os.path.join(root, name + ".part"), "wb") as f:
                    f.write(data)
                os.replace(os.path.join(root, name + ".part"), os.path.join(root, name))

            def get_shots():
                src = os.path.join(root, "shots")
                for n in sorted(os.listdir(src)) if os.path.isdir(src) else []:
                    shutil.copyfile(os.path.join(src, n), os.path.join(a.shots, n))
        elif a.android:
            if not a.apk_on_mac and (not a.apk or not os.path.exists(a.apk)):
                raise SystemExit("--android needs --apk <the test APK> or --apk-on-mac <its name there>")
            q = shlex.quote
            mac = shlex.split(os.environ.get("LIVE_MAC_CMD", "ssh mac"))
            host = os.environ.get("LIVE_MAC_HOST", "mac")
            scratch = a.mac_scratch
            subprocess.run([*mac, f"mkdir -p {scratch}/live-{nonce}"], check=True, env=node.env)
            files = [*([] if a.apk_on_mac else [a.apk]), os.path.join(APP_DIR, "android", "live-emu.sh"),
                     os.path.join(MEDIA, "photo.heic"), os.path.join(MEDIA, "video-hdr.mov")]
            subprocess.run(["scp", "-q", *files, f"{host}:{scratch}/"], check=True, env=node.env)
            mac_env = "true"
            if os.environ.get("LIVE_ANDROID_ENV"):
                # Expanded on the Mac (it may name $HOME there): the driver's own setting, not input from elsewhere.
                mac_env = f"export ANTENNA_ANDROID_ENV=\"{os.environ['LIVE_ANDROID_ENV']}\""
            if a.call:
                # A TURN relay of this run only, on this computer's loopback; its secret is made here, written to files
                # (0600) and never put on a command line. The emulator reaches it over TCP through `ssh -R` to the Mac
                # (10.0.2.2 is the Mac's loopback seen from the emulator): this host takes nothing from the Mac but SSH,
                # and UDP does not cross the tunnel. This node's peer uses it over UDP; the relayed addresses of both
                # are here.
                secret = secrets.token_hex(32)
                sf = os.path.join(root, "turn-secret")
                with open(os.open(sf, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
                    f.write(secret + "\n")
                port = 30000 + secrets.randbelow(20000)
                turn = subprocess.Popen([a.calls_check, "turn", "--listen", f"127.0.0.1:{port}",
                                         "--tcp-listen", f"127.0.0.1:{port}", "--secret-file", sf], env=node.env)
                mac_port = 30000 + secrets.randbelow(20000)
                tunnel = subprocess.Popen(["ssh", "-N", "-o", "ExitOnForwardFailure=yes",
                                           "-R", f"127.0.0.1:{mac_port}:127.0.0.1:{port}", host], env=node.env)
                time.sleep(3)
                if tunnel.poll() is not None or turn.poll() is not None:
                    raise SystemExit("the relay or its tunnel to the Mac did not start")
                rf = os.path.join(root, "relay")
                with open(os.open(rf, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
                    f.write(f"livetest|turn:10.0.2.2:{mac_port}?transport=tcp|{secret}\n")
                subprocess.run(["scp", "-q", rf, f"{host}:{scratch}/live-{nonce}/relay"], check=True, env=node.env)
                mac_env += f" && export ANTENNA_LIVE_RELAY_FILE={scratch}/live-{nonce}/relay"
                # This node's own relay too: a link is added before its code is compared, so the phone is at level 1–2
                # here, where a call may use relays only, and the answering side needs one of its own
                node.cli("call-relay", "add", "--url", f"turn:127.0.0.1:{port}?transport=udp", "--secret-file", sf,
                         "livetest")
            runner = os.environ.get("LIVE_MAC_RUNNER", "")
            apk = a.apk_on_mac or os.path.basename(a.apk)
            # The job writes its process id first: ending this side's ssh does not end a job waiting in the Mac's
            # queue (no terminal, no hangup), so the cleanup below stops it by that id.
            test = subprocess.Popen(
                [*mac, f"{mac_env} && cd {scratch} && echo $$ > live-{nonce}/job.pid && exec env {runner} bash "
                       f"live-emu.sh {q(apk)} {q(link)} {nonce} \"$PWD/live-{nonce}/code\" \"$PWD\""],
                env=node.env)

            def stop_mac_job():
                # Only this run's job: the id it wrote, and only while that process still names this run (an id
                # that ended may be reused); then its folder, which holds the relay's secret.
                subprocess.run([*mac, f"cd {scratch} && j=$(cat live-{nonce}/job.pid 2>/dev/null); "
                                      f"if [ -n \"$j\" ] && ps -p \"$j\" -o command= | grep -q {nonce}; then "
                                      f"kill \"$j\"; fi; rm -rf live-{nonce}"],
                               env=node.env)

            def put_code(code):
                subprocess.run([*mac, f"cd {scratch}/live-{nonce} && printf %s {q(code)} > code.part && mv code.part code"],
                               check=True, env=node.env)
        else:
            # The code file sits in the run's folder on the Mac; the simulator's app reads the Mac's files directly.
            remote = f"{a.mac_dir}/apps/antenna_desktop/build/live-{nonce}"
            q = shlex.quote
            mac_env = "export PATH=$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
            # The simulator kind for ios/live-sim.sh, e.g. LIVE_DEVICE=iPhone-Duo LIVE_RUNTIME=iOS-27-1.
            for k in ("LIVE_DEVICE", "LIVE_RUNTIME", "LIVE_LANG"):
                if os.environ.get(k):
                    mac_env += f" && export {k}={q(os.environ[k])}"
            # How to run a shell line on the Mac (LIVE_MAC_CMD, default `ssh mac`) and an optional wrapper for the
            # simulator job there (LIVE_MAC_RUNNER, e.g. a queue that keeps one simulator at a time).
            mac = shlex.split(os.environ.get("LIVE_MAC_CMD", "ssh mac"))
            runner = os.environ.get("LIVE_MAC_RUNNER", "")
            if not a.call:
                mac_env += " && export LIVE_SMOKE=1" + (" LIVE_SHOTS=1" if a.shots else "")
            if a.call:
                mac_env += " && export LIVE_TEST=integration_test/call_live_test.dart"
                if os.environ.get("LIVE_DEFINES_FILE"):
                    mac_env += f" && export LIVE_DEFINES_FILE={os.environ['LIVE_DEFINES_FILE']}"
            test = subprocess.Popen(
                [*mac, f"{mac_env} && cd {a.mac_dir}/apps/antenna_desktop && mkdir -p build/live-{nonce} && "
                       f"{runner} ios/live-sim.sh {q(link)} {nonce} \"$PWD/build/live-{nonce}/code\""],
                env=node.env)

            def put_code(code):
                subprocess.run([*mac, f"cd {remote} && printf %s {q(code)} > code.part && mv code.part code"],
                               check=True, env=node.env)

            # The phone's step files: ios/live-sim.sh moves them from the app's container into the run's folder
            def has_step(name):
                return subprocess.run([*mac, f"test -e {remote}/step-{name}"], env=node.env).returncode == 0

            def put_file(name, data):
                subprocess.run([*mac, f"cd {remote} && base64 -d > {name}.part && mv {name}.part {name}"],
                               input=base64.b64encode(data), check=True, env=node.env)

            def get_shots():
                out = subprocess.run([*mac, f"cd {remote}/shots 2>/dev/null && COPYFILE_DISABLE=1 tar cf - *.png"], capture_output=True,
                                     env=node.env)
                if out.returncode == 0 and out.stdout:
                    subprocess.run(["tar", "xf", "-", "-C", a.shots], input=out.stdout, check=True)

        # A link invite adds the phone at once and the code is compared later in the chat (the phone's one short
        # step); a node that still asks for the code has it once the phone has connected and the keys are exchanged.
        def linked():
            return PHONE_LABEL in node.cli("contacts", check=False)[1].stdout

        def joined():
            if linked():
                return {"phase": "linked"}
            inv = node.invite(invite_id) or {}
            return inv if inv.get("sas") else None

        info = wait("the phone connected", joined, test, timeout=CONNECT_WAIT)
        log(f"phone connected, invite phase {info['phase']}")
        if info["phase"] != "linked":
            put_code(info["sas"])
            wait("the phone entered the code", lambda: (node.invite(invite_id) or {}).get("phase") == "needs_confirm",
                 test)
            v, _ = node.cli("pairing", "confirm", invite_id, password=True)
            if v.get("type") != "linked":
                raise SystemExit(f"confirm: {v}")
        log("linked")

        if a.call:
            # The phone calls once the link is up; the peer answers it here, holds it and checks what arrived. The
            # phone keeps its microphone muted (the simulator's is the Mac's), and libwebrtc then sends no audio.
            pw = os.path.join(root, "pw")
            with open(os.open(pw, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
                f.write(PASSWORD + "\n")
            peer = subprocess.Popen([a.calls_check, "peer", "--data-dir", node.dir, "--password-file", pw,
                                     "--calls", "1", "--wait", "10m", "--duration", "5m", "--other-muted"], env=node.env)
            rc = test.wait(900)
            try:
                prc = peer.wait(60)
            except subprocess.TimeoutExpired:
                peer.terminate()
                prc = -1
            ok = rc == 0 and prc == 0
            log("PASS" if ok else f"the call failed: phone test exit {rc}, peer exit {prc}")
            return 0 if ok else 1

        ping = f"ping from the phone {nonce}"
        wait("the phone's message", lambda: ping in node.cli("history", PHONE_LABEL, check=False)[1].stdout, test)
        log("phone's message received")
        node.cli("send", PHONE_LABEL, f"pong {nonce}")
        log("answer sent")
        if not a.android:
            def step(name):
                wait(f"the phone's step {name}", lambda: has_step(name), test, timeout=900)
            smoke(node, test, step, put_file, root)

        got = wait("the phone's photo, checked", lambda: phone_file(node, nonce), test)
        log(f"phone's photo received: {got.get('name')}, state {got.get('state')}, verdict {got.get('verdict')}, "
            f"mime {got.get('mime')}")
        if got.get("verdict") in (None, "failed", "threat"):
            raise SystemExit(f"the phone's photo did not pass the check: {got}")
        photo = os.path.join(root, f"computer-{nonce}.png")
        with open(photo, "wb") as f:
            f.write(png(48, 32, 90))
        node.cli("share", PHONE_LABEL, photo)
        log("photo sent")

        # The camera's HEIC photo and HEVC HDR video from the phone, in original quality (D-159): the owner accepts
        # them here and the saved files are the sent ones, byte for byte.
        for fixture, name in (("photo.heic", f"IMG-{nonce}.HEIC"), ("video-hdr.mov", f"IMG-{nonce}.MOV")):
            got = wait(f"the phone's {name}, checked", lambda n=name: named_file(node, n), test)
            log(f"phone's {name}: state {got.get('state')}, verdict {got.get('verdict')}, mime {got.get('mime')}")
            if got.get("verdict") in (None, "failed", "threat"):
                raise SystemExit(f"the phone's {name} did not pass the check: {got}")
            if got.get("state") != "accepted":
                node.cli("files", "accept", got["id"][:8])
            saved = wait(f"the phone's {name}, saved", lambda n=name: (named_file(node, n, ("accepted",)) or {})
                         .get("saved_path"), test)
            sent, received = sha256(os.path.join(MEDIA, fixture)), sha256(saved)
            log(f"sha256 sent {sent} received {received} {name}")
            if sent != received:
                raise SystemExit(f"{name} changed on the way")
        for fixture, ext in (("photo.heic", "heic"), ("video-hdr.mov", "mov")):
            p = os.path.join(root, f"computer-{nonce}.{ext}")
            shutil.copyfile(os.path.join(MEDIA, fixture), p)
            node.cli("share", PHONE_LABEL, p)
        log("photo and video sent")
        rc = test.wait(900)
        ok = rc == 0
        log("PASS" if ok else f"the phone test failed: exit {rc}")
    finally:
        if test is not None and test.poll() is None:
            test.terminate()
        if stop_mac_job is not None:
            stop_mac_job()
        for p in (tunnel, turn):
            if p is not None and p.poll() is None:
                p.terminate()
        if a.shots and not a.android and not a.call:
            os.makedirs(a.shots, exist_ok=True)
            try:
                get_shots()
                log(f"screens in {a.shots}: {', '.join(sorted(os.listdir(a.shots)))}")
            except (NameError, OSError, subprocess.CalledProcessError) as e:
                log(f"no screens copied: {e}")
        node.stop()
        if ok:
            shutil.rmtree(root, ignore_errors=True)
        else:
            log(f"kept {root} (antennad.log)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

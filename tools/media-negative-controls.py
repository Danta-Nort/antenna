#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Negative controls of D-159: take one protection out, run the test that guards it, expect a failure, put it back.

    python3 tools/media-negative-controls.py     # from the repository root; exit 0 when every test failed as it must

Edits the source in place for one test run each and always restores it; do not run it in a tree others are building.
"""
import subprocess, sys, os
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CARGO = os.path.expanduser("~/.cargo/bin/cargo")
CASES = [
  ("walker: truncation (size past the end + the end check)", "crates/antenna-files/src/media.rs",
   [("            Some(end) if end <= self.total => {}", "            Some(_) => {}"),
    ("        if self.body_left > 0 || self.pos != self.total {", "        if false {")],
   "antenna-files", "media::tests::a_truncated_box_tree_is_malformed"),
  ("mp4parse over the movie box", "crates/antenna-files/src/media.rs",
   [("    let ctx = match mp4parse::read_mp4(&mut Cursor::new(kept)) {", "    let ctx = match mp4parse::read_mp4(&mut Cursor::new(&kept[..0])) {\n        Err(_) => return Outcome::Parsed,")],
   "antenna-files", "media::tests::an_overlapping_box_tree_is_malformed"),
  ("chunk offsets inside the file", "crates/antenna-files/src/media.rs",
   [("            && let Some(bad) = stco.offsets.iter().find(|o| **o >= total)", "            && let Some(bad) = stco.offsets.iter().find(|o| **o >= u64::MAX)")],
   "antenna-files", "media::tests::an_overlapping_box_tree_is_malformed"),
  ("brand and content agree (one meta for a photo)", "crates/antenna-files/src/media.rs",
   [("        if layout.meta != 1 {", "        if false {")],
   "antenna-files", "media::tests::a_wrong_brand_is_malformed"),
  ("executables under the camera's names", "crates/antenna-files/src/detect.rs",
   [('        "heic", "heif", "hif", "avif", "m4v",\n', "")],
   "antenna-files", "detect::tests::disguised"),
  ("the phone passes a container only when it parsed whole", "crates/antenna-files/src/in_process.rs",
   [("    if report.kind.is_media()\n        && report.verdict != Verdict::Failed", "    if false\n        && report.verdict != Verdict::Failed")],
   "antenna-files", "in_process::tests::broken_or_disguised_containers_fail_closed"),
  ("the trust floor for photos and videos on the phone", "crates/antenna-core/src/files.rs",
   [("            Some(r) if trust < IN_PROCESS_MIN_TRUST => r,", "            Some(r) if trust < 1 => r,")],
   "antenna-core", "files::tests::an_embedded_core_checks_the_cameras_photo_and_video_from_level_3"),
  ("a parsed photo or video needs no core preview to be clean", "crates/antenna-files/src/worker.rs",
   [("        if req.pixels && preview.is_none() && !parsed_media {", "        if req.pixels && preview.is_none() {")],
   "antenna-files", "in_process::tests::a_photo_and_a_video_from_the_camera_pass_by_their_structure"),
]
env = dict(os.environ, CARGO_BUILD_JOBS="8")
bad = 0
for what, path, edits, pkg, test in CASES:
    p = os.path.join(ROOT, path)
    orig = open(p).read()
    s = orig
    for a, b in edits:
        assert s.count(a) == 1, (what, a)
        s = s.replace(a, b)
    open(p, "w").write(s)
    try:
        r = subprocess.run(["nice", "-n", "10", CARGO, "test", "-p", pkg, "--lib", "--locked", "--", "--exact", test],
                           cwd=ROOT, env=env, capture_output=True, text=True)
    finally:
        open(p, "w").write(orig)
    out = r.stdout + r.stderr
    failed = r.returncode != 0 and "test result: FAILED" in out
    print(f"{'FAILS (good)' if failed else 'PASSES (bad)'}: {what} -> {test}")
    if not failed:
        bad += 1
        print(out[-2000:])
sys.exit(bad)

#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Build check: no speech recogniser of ours can run off the device (D-223, LIVE-TRANSCRIPT §5).

Every Swift file of the repository (third-party code aside) is read:
- speech is recognised only inside the shared package `apps/AntennaEar`: any other file naming `SFSpeechRecognizer`,
  `SpeechAnalyzer`, `SpeechTranscriber` or `DictationTranscriber` fails;
- inside it, every file that makes a classic recognition request (`SFSpeechAudioBufferRecognitionRequest(`,
  `SFSpeechURLRecognitionRequest(`) sets `requiresOnDeviceRecognition = true` and never `= false`.

Run: `python3 tools/check-on-device-speech.py` (exit 1 on a finding). `--self-test` runs the check on planted
violations first (the negative control: each must be caught) and then on the tree.
"""

import pathlib
import re
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EAR = pathlib.Path("apps/AntennaEar")
SKIP = ("third_party", ".build", "Pods", "build", ".dart_tool")
ENGINES = re.compile(r"\b(SFSpeechRecognizer|SpeechAnalyzer|SpeechTranscriber|DictationTranscriber)\b")
REQUEST = re.compile(r"\bSF(SpeechAudioBuffer|SpeechURL)RecognitionRequest\s*\(")
ON = re.compile(r"\.requiresOnDeviceRecognition\s*=\s*true\b")
OFF = re.compile(r"\.requiresOnDeviceRecognition\s*=\s*false\b")


def strip_comments(src: str) -> str:
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


def findings(root: pathlib.Path) -> list[str]:
    out = []
    for p in sorted(root.rglob("*.swift")):
        rel = p.relative_to(root)
        if any(part in SKIP for part in rel.parts):
            continue
        code = strip_comments(p.read_text(encoding="utf-8", errors="replace"))
        inside = rel.parts[: len(EAR.parts)] == EAR.parts
        if not inside and ENGINES.search(code):
            out.append(f"{rel}: speech recognition outside {EAR} (use the shared ear)")
        if REQUEST.search(code) and not ON.search(code):
            out.append(f"{rel}: a recognition request without requiresOnDeviceRecognition = true")
        if OFF.search(code):
            out.append(f"{rel}: requiresOnDeviceRecognition = false")
    return out


def self_test() -> None:
    cases = {
        "apps/AntennaEar/Sources/A.swift": "let r = SFSpeechAudioBufferRecognitionRequest()\n",
        "apps/AntennaEar/Sources/B.swift": (
            "let r = SFSpeechAudioBufferRecognitionRequest()\nr.requiresOnDeviceRecognition = true\n"
            "r.requiresOnDeviceRecognition = false\n"
        ),
        "apps/antenna_desktop/ios/Runner/C.swift": "let r = SFSpeechRecognizer(locale: l)\n",
        "apps/AntennaEar/Sources/D.swift": (
            "// r.requiresOnDeviceRecognition = true\nlet r = SFSpeechURLRecognitionRequest(url: u)\n"
        ),
    }
    with tempfile.TemporaryDirectory() as d:
        root = pathlib.Path(d)
        for rel, src in cases.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(src)
        (root / "apps/AntennaEar/Sources/Ok.swift").write_text(
            "let r = SFSpeechAudioBufferRecognitionRequest()\nr.requiresOnDeviceRecognition = true\n"
        )
        got = findings(root)
        for rel in cases:
            assert any(f.startswith(rel) for f in got), f"self-test: {rel} not caught: {got}"
        assert not any(f.startswith("apps/AntennaEar/Sources/Ok.swift") for f in got), got
    print(f"self-test: {len(cases)} planted violations caught, the clean file passes")


def main() -> int:
    if "--self-test" in sys.argv:
        self_test()
    found = findings(ROOT)
    for f in found:
        print(f)
    if found:
        return 1
    print("on-device speech: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())

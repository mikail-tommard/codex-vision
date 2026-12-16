#!/usr/bin/env python3
"""Stage the offline speech recognizers inside Codex Vision.app, without pip."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "bin/live-build/voice"
BUILD = ROOT / ("bin/live-build" if "--stage" in sys.argv else "bin")
CONTENTS = BUILD / "Codex Vision.app/Contents"
RU_MODEL = "vosk-model-small-ru-0.22"
EN_MODEL = "vosk-model-small-en-us-0.15"


def artifact(name, url, expected):
    path = CACHE / name
    if not path.exists():
        print(f"Downloading {name}", flush=True)
        part = CACHE / (name + ".part")
        subprocess.run(["/usr/bin/curl", "-fsSL", "--proto", "=https", "--retry", "2",
                        "--max-time", "240", "--max-filesize", "50000000",
                        "--output", str(part), url], check=True)
        if hashlib.sha256(part.read_bytes()).hexdigest() != expected:
            sys.exit(f"Unverified download: {name}")
        part.replace(path)
    if path.stat().st_size > 50_000_000 or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
        sys.exit(f"Unexpected checksum: {path}")
    return path


def prepare():
    CACHE.mkdir(parents=True, exist_ok=True)
    wheel = artifact(
        "vosk-0.3.44.whl",
        "https://files.pythonhosted.org/packages/44/19/5e8299237bc2005c3d155d3b48adba6fd6484465ad5c970302fc1d37947d/vosk-0.3.44-py3-none-macosx_10_6_universal2.whl",
        "029d0b3d6a5cff874c575b8a5814a4cccfb37608cff52e846c02a8c67a882801")
    models = {RU_MODEL: artifact(
        "vosk-ru.zip", f"https://alphacephei.com/vosk/models/{RU_MODEL}.zip",
        "961d5ff98a17f4aa6de69864d0aa71fa5bac682301d2b5d17a3f24c5c99a46d4")}
    if "--english" in sys.argv or (CACHE / "vosk-en.zip").exists():
        models[EN_MODEL] = artifact(
            "vosk-en.zip", f"https://alphacephei.com/vosk/models/{EN_MODEL}.zip",
            "30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498")
    license_file = artifact(
        "Apache-2.0.txt", "https://www.apache.org/licenses/LICENSE-2.0.txt",
        "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30")
    if "--cache-only" in sys.argv:
        return
    lib = CONTENTS / "Frameworks/libvosk.dylib"
    lib.parent.mkdir(exist_ok=True, parents=True)
    with zipfile.ZipFile(wheel) as archive:
        lib.write_bytes(archive.read("vosk/libvosk.dyld"))
    lib.chmod(0o755)
    resources = CONTENTS / "Resources/Voice"
    resources.mkdir(exist_ok=True, parents=True)
    for model, path in models.items():
        with zipfile.ZipFile(path) as archive:
            for entry in archive.infolist():
                parts = Path(entry.filename).parts
                if not parts or parts[0] != model or ".." in parts:
                    sys.exit("Unexpected Vosk model path")
                if entry.is_dir():
                    continue
                out = resources.joinpath(*parts)
                out.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(entry) as src, out.open("wb") as target:
                    shutil.copyfileobj(src, target)
    shutil.copyfile(license_file, resources / "Apache-2.0.txt")
    (resources / "NOTICE.txt").write_text(
        "Vosk API 0.3.44 by Alpha Cephei. https://github.com/alphacep/vosk-api\n"
        f"Models: {', '.join(models)}. https://alphacephei.com/vosk/models\n"
        "Available under the Apache License, Version 2.0. See Apache-2.0.txt.\n",
        encoding="utf-8")


if __name__ == "__main__":
    prepare()

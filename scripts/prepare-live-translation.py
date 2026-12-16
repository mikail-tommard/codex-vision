#!/usr/bin/env python3
"""Build a native, optional offline translator without installing Python packages."""
import hashlib
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "bin/live-build/translation"
BUILD = ROOT / ("bin/live-build" if "--stage" in sys.argv else "bin")
CONTENTS = BUILD / "Codex Vision.app/Contents"
RES = CONTENTS / "Resources/Translation"
LIBS = CONTENTS / "Frameworks"
CT = "4.9.3"
SP = "0.2.1"
WHEELS = {
    "x86_64": ("ab/13/90c668f918b9cd41027aec1ef138f991cae5e11f650e34b8051dabb16c8d",
               "8c9f113bb53a206b19d67d37058b293f715e67bb7d86eefd0d92f37dbaec787c"),
    "arm64": ("b2/d0/ce6a9498332cb70173dd313cd5f9c4aa272f56f335dd3e2ce3e3ca03fb24",
              "e642051d8307b1fa5d3323bf76bb7e6d1e37a5619047f8350e2f5109d438394b"),
}
MODELS = {
    "en_ru": "591d743ae103752b88ffc38785c50421320f4eff93c8967e0d3d2e14d4e27811",
    "ru_en": "e9ba8bf722d10a4a4c39f74289d5938fd47eac08dbe4ed0afd22d89445a5c3ac",
}
ASR = {
    "x86_64": ("45/a3/2f56430a1ee89285ff7777d340a1ea243cec3344e72d2c57b8987477fdb2",
               "10_15", "aa987e6d3bc75b09608cb15b77d6310f5ca68e20c0ed0fd47cf973b1b3f852ca"),
    "arm64": ("23/9b/28d6b76762ced68a3f90328b14117edece2e833f276526b4ef24a1d1197e",
              "11_0", "e5ee190b0ec1ffb00b8bacb1b4b3aed1ad6ae4d4d16b9a4f245244cfe9c18e4a"),
}
ENGLISH = {
    "encoder.onnx": "d4881c57449d581e0770fd53fa66c2fdc6cd167d92ece7c715e603defc96d9d4",
    "decoder.onnx": "455ba38466fce8d5a57e7db68a323b684079ca4d9e1dd93a740d9b2429aae3b1",
    "joiner.onnx": "d406f616736350e2a7df3e39398b78eb2fc1a2ca6973a19d3853fa3227e25b52",
    "tokens.txt": "396dbeb5f4858875690716084f54e90d339679d0ba3e6b5b584f3d7589254d2d",
}


def artifact(name, url, expected):
    path = CACHE / name
    candidate = path
    if not path.exists():
        print(f"Downloading {name}", flush=True)
        candidate = CACHE / (name + ".part")
        subprocess.run(["/usr/bin/curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--retry", "2", "--max-time", "480", "--max-filesize", "220000000",
                        "-o", candidate, url], check=True)
    digest = hashlib.sha256()
    with candidate.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected:
        sys.exit(f"Unexpected checksum: {candidate}")
    if candidate != path:
        candidate.replace(path)
    return path


def sources(repo, version, digest):
    name = f"{repo.split('/')[1]}-{version}"
    path = artifact(name + ".tar.gz", f"https://codeload.github.com/{repo}/tar.gz/refs/tags/v{version}", digest)
    with tarfile.open(path) as archive:
        for member in archive:
            parts = Path(member.name).parts
            if not parts or parts[0] != name or ".." in parts:
                sys.exit("Unexpected source path")
            if not member.isfile() or (repo.startswith("OpenNMT") and parts[1] not in ("include", "LICENSE")):
                continue
            out = CACHE.joinpath(*parts)
            data = archive.extractfile(member).read()
            if not out.exists() or out.read_bytes() != data:
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(data)
    return CACHE / name


def native_helper():
    if not shutil.which("cmake"):
        sys.exit("CMake is required to build the optional translation helper")
    arch = platform.machine()
    shard, digest = WHEELS[arch]
    wheel = f"ctranslate2-{CT}-cp39-cp39-macosx_11_0_{arch}.whl"
    archive = artifact(wheel, f"https://files.pythonhosted.org/packages/{shard}/{wheel}", digest)
    lib = f"libctranslate2.{CT}.dylib"
    with zipfile.ZipFile(archive) as source:
        for name in [lib] + (["libiomp5.dylib"] if arch == "x86_64" else []):
            (LIBS / name).write_bytes(source.read("ctranslate2/.dylibs/" + name))
    ct = sources("OpenNMT/CTranslate2", CT, "617a47c0879cad3ead9f937644c2bf968faf7b1cd9b26868cfeb0abb5c39153a")
    sp = sources("google/sentencepiece", SP, "c1a59e9259c9653ad0ade653dadff074cd31f0a6ff2a11316f67bee4189a8f1b")
    build = CACHE / f"sentencepiece-build-{SP}-{arch}"
    subprocess.run(["cmake", "-S", sp, "-B", build, "-DSPM_ENABLE_SHARED=OFF", "-DSPM_ENABLE_TCMALLOC=OFF",
                    "-DSPM_DISABLE_EMBEDDED_DATA=ON", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5",
                    "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_DEPLOYMENT_TARGET=13.0",
                    "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"], check=True)
    subprocess.run(["cmake", "--build", build, "--target", "sentencepiece-static", "--parallel", "3"], check=True)
    helper = CONTENTS / "Helpers/vision-translate"
    subprocess.run(["/usr/bin/clang++", "-std=c++17", "-O2", "-mmacosx-version-min=13.0",
                    "-isystem", ct / "include", "-isystem", sp / "src", ROOT / "macos/Translation/main.cpp",
                    build / "src/libsentencepiece.a", LIBS / lib, "-Wl,-headerpad_max_install_names",
                    "-o", helper], check=True)
    subprocess.run(["/usr/bin/install_name_tool", "-change", f"/DLC/ctranslate2/.dylibs/{lib}",
                    f"@executable_path/../Frameworks/{lib}", helper], check=True)
    shutil.copyfile(ct / "LICENSE", RES / "CTranslate2-LICENSE")
    shutil.copyfile(sp / "LICENSE", RES / "SentencePiece-LICENSE")
    for path in (sp / "third_party").glob("*/LICENSE"):
        shutil.copyfile(path, RES / (path.parent.name + "-LICENSE"))
    (RES / "NOTICE.txt").write_text(
        f"CTranslate2 {CT} (OpenNMT) https://github.com/OpenNMT/CTranslate2\n"
        f"SentencePiece {SP} (Google) https://github.com/google/sentencepiece\n"
        "Native CTranslate2 runtime from PyPI, including Intel OpenMP on Intel Macs.\n"
        "Argos Translate en-ru and ru-en 1.9 by Aleksey Kutashov. See each model's README.md.\n"
        "https://github.com/argosopentech/argospm-index\n", encoding="utf-8")


def english_video():
    arch = platform.machine()
    shard, target, digest = ASR[arch]
    wheel = f"sherpa_onnx_core-2.0.4-py3-none-macosx_{target}_{arch}.whl"
    archive = artifact(wheel, f"https://files.pythonhosted.org/packages/{shard}/{wheel}", digest)
    with zipfile.ZipFile(archive) as source:
        for name in ["libsherpa-onnx-c-api.dylib", "libonnxruntime.dylib"]:
            (LIBS / name).write_bytes(source.read("sherpa_onnx/lib/" + name))
        source.extract("sherpa_onnx/include/sherpa-onnx/c-api/c-api.h", CACHE)
    subprocess.run(["/usr/bin/clang++", "-std=c++17", "-O2", "-mmacosx-version-min=13.0", "-dynamiclib",
                    "-isystem", CACHE / "sherpa_onnx/include", ROOT / "macos/Translation/English.cpp",
                    "-L", LIBS, "-lsherpa-onnx-c-api", "-Wl,-rpath,@loader_path",
                    "-Wl,-install_name,@rpath/libvision-english.dylib", "-o", LIBS / "libvision-english.dylib"], check=True)
    directory = CONTENTS / "Resources/Voice/EnglishVideo"
    directory.mkdir(parents=True, exist_ok=True)
    repo = "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06"
    revision = "572aaf4e2e0c603c3fc2a574d096e755a178faa1"
    for name, digest in ENGLISH.items():
        file = artifact("kroko-" + name, f"{repo}/resolve/{revision}/{name}", digest)
        shutil.copyfile(file, directory / name)
    for name, url, sha in [
        ("kroko-readme.md", "https://huggingface.co/Banafo/Kroko-ASR/raw/d45212aeb212dd66083dd22710c9954f40ff8cc1/README.md",
         "5dcbcb53450162e604596fbeffe0d0e22f87ff7294fbdd3f7dd1ae2011e72dc9"),
        ("sherpa-LICENSE", "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.4/LICENSE",
         "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        ("onnxruntime-LICENSE", "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.28.2/LICENSE",
         "2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c"),
        ("onnxruntime-ThirdPartyNotices.txt", "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.28.2/ThirdPartyNotices.txt",
         "0e07b95f3a8d6230037707c5c4a2b554d12c4cb67369669ac255635528ffcee2")]:
        shutil.copyfile(artifact(name, url, sha), directory / name)
    (directory / "NOTICE.txt").write_text(
        "English video speech recognition, separate from command dictation.\n"
        "Kroko ASR English community model by Banafo, CC-BY-SA. https://huggingface.co/Banafo/Kroko-ASR\n"
        f"Unmodified ONNX export from {repo}/tree/{revision}\n"
        "sherpa-onnx 2.0.4 by k2-fsa contributors. https://github.com/k2-fsa/sherpa-onnx\n"
        "ONNX Runtime 1.28.2 by Microsoft. https://github.com/microsoft/onnxruntime\n", encoding="utf-8")


def models():
    for pair, digest in MODELS.items():
        name = f"translate-{pair}-1_9"
        file = artifact(name + ".argosmodel", f"https://argos-net.com/v1/{name}.argosmodel", digest)
        with zipfile.ZipFile(file) as archive:
            for part in ["README.md", "metadata.json", "sentencepiece.model", "model/model.bin",
                         "model/config.json", "model/shared_vocabulary.json"]:
                out = RES / pair / part
                out.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(name + "/" + part) as source, out.open("wb") as target:
                    shutil.copyfileobj(source, target)


if __name__ == "__main__":
    for directory in [CACHE, RES, LIBS, CONTENTS / "Helpers"]:
        directory.mkdir(parents=True, exist_ok=True)
    native_helper()
    english_video()
    models()

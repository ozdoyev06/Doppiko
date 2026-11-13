#!/usr/bin/env python3
"""Build a pinned CPU-only keyword worker and verify its optional local model.

No microphone, keychain, audio files, global package installation or OpenAI API.
Temporary CMake/source archives are removed; reusable static CPU libraries stay.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import uuid
import zipfile

VERSION = "1.8.3"
SOURCE_COMMIT = "2eeeba56e9edd762b4b38467bab96c2517163158"
SOURCE_URL = "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/" + SOURCE_COMMIT
SOURCE_SHA256 = "089b898aa83b24a8321e0fd554eeb0967fb03dd687e27f6374c72d3363b5b429"
SOURCE_BYTES = 7_901_615
CMAKE_URL = "https://files.pythonhosted.org/packages/6e/0c/8a4ba1841436e5fb505bdb98f5194e0147c80d49dd69c4e24774ba613ba0/cmake-3.25.2-py2.py3-none-macosx_10_10_universal2.macosx_10_10_x86_64.macosx_11_0_arm64.macosx_11_0_universal2.whl"
CMAKE_SHA256 = "962224cfb988ce9c9f3223de9cea68cd3a9d7c0f251866aee5db4620bed2ef73"
CMAKE_BYTES = 45_064_103
MODEL_URL = "https://huggingface.co/ggerganov/whisper.cpp/resolve/f281eb45af861ab5e5297d23694b7d46e090c02c/ggml-tiny-q5_1.bin"
MODEL_SHA256 = "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7"
MODEL_BYTES = 32_152_673
ROOT = Path(__file__).resolve().parent.parent
CACHE = ROOT / ".build/wake-runtime" / VERSION
CPU = CACHE / "cpu-runtime"
HELPER = CACHE / "DoppikoWakeHelper"
MODEL = Path.home() / "Library/Application Support/Doppiko/Voice/ggml-tiny-q5_1.bin"
LIBRARIES = {"libwhisper.a", "libggml.a", "libggml-base.a", "libggml-cpu.a", "libggml-blas.a"}


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def private_directory(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.is_symlink() or path.stat().st_uid != os.getuid() or not path.is_dir():
        raise RuntimeError("unsafe_asset_directory")
    path.chmod(0o700)


def download(url, path, expected_size, expected_hash):
    if path.exists():
        if path.is_symlink() or not path.is_file() or path.stat().st_size != expected_size or digest(path) != expected_hash:
            raise RuntimeError("existing_asset_checksum_mismatch")
        return
    private_directory(path.parent)
    pending = path.with_name(path.name + ".download-" + uuid.uuid4().hex)
    h = hashlib.sha256()
    count = 0
    try:
        request = urllib.request.Request(url, headers={"User-Agent": "Doppiko-Local-Wake/1", "Accept-Encoding": "identity"})
        with urllib.request.urlopen(request, timeout=45) as response, pending.open("xb") as output:
            pending.chmod(0o600)
            while True:
                block = response.read(256 * 1024)
                if not block:
                    break
                count += len(block)
                if count > expected_size:
                    raise RuntimeError("asset_exceeded_expected_size")
                h.update(block)
                output.write(block)
            output.flush()
            os.fsync(output.fileno())
        if count != expected_size or h.hexdigest() != expected_hash:
            raise RuntimeError("download_checksum_mismatch")
        os.replace(pending, path)
    finally:
        pending.unlink(missing_ok=True)


def toolchain():
    developers = [os.environ.get("DEVELOPER_DIR"), "/Applications/Xcode.app/Contents/Developer", "/Applications/Xcode-15.4.0.app/Contents/Developer"]
    for value in developers:
        if not value:
            continue
        developer = Path(value)
        clang = developer / "Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
        sdk = Path(os.environ.get("DOPPIKO_SDK", str(developer / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")))
        if clang.is_file() and sdk.is_dir():
            return clang, clang.with_name("clang++"), sdk
    clang = Path(subprocess.check_output(["/usr/bin/xcrun", "--find", "clang"], text=True).strip())
    sdk = Path(subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
    if not clang.is_file() or not sdk.is_dir():
        raise RuntimeError("macos_compiler_unavailable")
    return clang, clang.with_name("clang++"), sdk


def cpu_manifest(path):
    return {"version": VERSION, "sourceCommit": SOURCE_COMMIT, "sourceSHA256": SOURCE_SHA256,
            "architecture": platform.machine(), "metal": False, "coreML": False,
            "files": {str(p.relative_to(path)): digest(p) for p in sorted(path.rglob("*")) if p.is_file() and p.name != "verified-cpu.json"}}


def extract_tools(archive, destination):
    with zipfile.ZipFile(archive) as bundle:
        for entry in bundle.infolist():
            if entry.filename != "cmake/data/bin/cmake" and not entry.filename.startswith("cmake/data/share/cmake-3.25/"):
                continue
            relative = PurePosixPath(entry.filename).relative_to("cmake/data")
            if ".." in relative.parts or relative.is_absolute():
                raise RuntimeError("unsafe_build_tool_path")
            target = destination.joinpath(*relative.parts)
            if entry.is_dir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.open(entry) as source, target.open("wb") as output:
                    shutil.copyfileobj(source, output)
                target.chmod(0o755 if relative == PurePosixPath("bin/cmake") else 0o644)


def extract_source(archive, destination):
    with tarfile.open(archive) as bundle:
        for entry in bundle:
            parts = PurePosixPath(entry.name).parts[1:]
            if not parts or ".." in parts:
                continue
            top = parts[0]
            include = top in ["CMakeLists.txt", "LICENSE", "cmake", "include", "src"] or parts == ("bindings", "javascript", "package-tmpl.json")
            if top == "ggml" and len(parts) > 1:
                include = parts[1] in ["CMakeLists.txt", "LICENSE", "cmake", "include"] or (parts[1] == "src" and (len(parts) == 2 or "." in parts[2] or parts[2] in ["ggml-cpu", "ggml-blas"]))
            if not include:
                continue
            target = destination.joinpath(*parts)
            if entry.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif entry.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.extractfile(entry) as source, target.open("wb") as output:
                    shutil.copyfileobj(source, output)
            else:
                raise RuntimeError("unexpected_source_archive_entry")


def retain_cpu_libraries(source, build):
    stage = CACHE / (".cpu-runtime-" + uuid.uuid4().hex)
    stage.mkdir(mode=0o700)
    try:
        libraries = list(build.rglob("*.a"))
        if {path.name for path in libraries} != LIBRARIES:
            raise RuntimeError("unexpected_cpu_libraries")
        (stage / "lib").mkdir()
        for path in libraries:
            shutil.copy2(path, stage / "lib" / path.name)
        headers = stage / "include/whisper"
        headers.mkdir(parents=True)
        shutil.copy2(source / "include/whisper.h", headers)
        for path in (source / "ggml/include").glob("*.h"):
            shutil.copy2(path, headers)
        manifest = cpu_manifest(stage)
        (stage / "verified-cpu.json").write_text(json.dumps(manifest, indent=2) + "\n")
        stage.rename(CPU)
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def prepare_cpu_runtime():
    private_directory(CACHE)
    manifest = CPU / "verified-cpu.json"
    if CPU.exists():
        if not manifest.is_file() or json.loads(manifest.read_text()) != cpu_manifest(CPU):
            raise RuntimeError("cached_cpu_manifest_mismatch")
        return
    source = CACHE / "source"
    build = CACHE / "cpu-build"
    cmake = CACHE / "cmake-tool/bin/cmake"
    # A completed same-source development build can be retained without
    # downloading tools again. CMake settings must prove the CPU-only boundary.
    cache = build / "CMakeCache.txt"
    if cache.is_file() and {p.name for p in build.rglob("*.a")} == LIBRARIES:
        settings = cache.read_text()
        if "GGML_METAL:BOOL=OFF" not in settings or "WHISPER_COREML:BOOL=OFF" not in settings:
            raise RuntimeError("existing_build_not_cpu_only")
        retain_cpu_libraries(source, build)
        return
    if not cmake.is_file():
        archive = CACHE / "cmake.whl"
        download(CMAKE_URL, archive, CMAKE_BYTES, CMAKE_SHA256)
        try:
            extract_tools(archive, CACHE / "cmake-tool")
        finally:
            archive.unlink(missing_ok=True)
    if not (source / "bindings/javascript/package-tmpl.json").is_file():
        archive = CACHE / "whisper-source.tar.gz"
        download(SOURCE_URL, archive, SOURCE_BYTES, SOURCE_SHA256)
        try:
            extract_source(archive, source)
        finally:
            archive.unlink(missing_ok=True)
    cc, cxx, sdk = toolchain()
    arguments = [str(cmake), "-S", str(source), "-B", str(build), "-G", "Unix Makefiles",
        "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_C_COMPILER=" + str(cc), "-DCMAKE_CXX_COMPILER=" + str(cxx),
        "-DCMAKE_OSX_SYSROOT=" + str(sdk), "-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0", "-DCMAKE_OSX_ARCHITECTURES=" + platform.machine(),
        "-DBUILD_SHARED_LIBS=OFF", "-DWHISPER_BUILD_EXAMPLES=OFF", "-DWHISPER_BUILD_TESTS=OFF", "-DWHISPER_COREML=OFF",
        "-DWHISPER_FFMPEG=OFF", "-DWHISPER_CURL=OFF", "-DGGML_METAL=OFF", "-DGGML_OPENMP=OFF", "-DGGML_BACKEND_DL=OFF",
        "-DGGML_BLAS=ON", "-DGGML_NATIVE=ON"]
    environment = dict(os.environ, GIT_CEILING_DIRECTORIES=str(source.parent))
    with (CACHE / "cpu-build.log").open("w") as log:
        subprocess.run(arguments, check=True, stdout=log, stderr=subprocess.STDOUT, env=environment)
        subprocess.run([str(cmake), "--build", str(build), "--config", "Release", "--parallel", "2"], check=True,
                       stdout=log, stderr=subprocess.STDOUT, env=environment)
    retain_cpu_libraries(source, build)


def prepare_helper():
    prepare_cpu_runtime()
    manifest_path = CACHE / "verified-helper.json"
    identity = {"sourceSHA256": digest(ROOT / "Sources/DoppikoWakeHelper/main.mm"),
                "cpuManifestSHA256": digest(CPU / "verified-cpu.json"), "architecture": platform.machine()}
    if HELPER.is_file() and manifest_path.is_file():
        previous = json.loads(manifest_path.read_text())
        if all(previous.get(key) == value for key, value in identity.items()) and previous.get("binarySHA256") == digest(HELPER):
            return
    _, compiler, sdk = toolchain()
    pending = HELPER.with_name(HELPER.name + ".build-" + uuid.uuid4().hex)
    arguments = [str(compiler), "-std=c++17", "-O2", "-fobjc-arc", "-target", platform.machine() + "-apple-macosx14.0",
                 "-isysroot", str(sdk), "-I", str(CPU / "include"), "-framework", "Foundation", "-framework", "Accelerate",
                 str(ROOT / "Sources/DoppikoWakeHelper/main.mm")]
    for library in sorted((CPU / "lib").glob("*.a")):
        arguments += ["-Xlinker", "-force_load", "-Xlinker", str(library)]
    arguments += ["-o", str(pending)]
    try:
        with (CACHE / "helper-build.log").open("w") as log:
            subprocess.run(arguments, check=True, stdout=log, stderr=subprocess.STDOUT)
        os.replace(pending, HELPER)
    finally:
        pending.unlink(missing_ok=True)
    identity["binarySHA256"] = digest(HELPER)
    manifest_path.write_text(json.dumps(identity, indent=2) + "\n")
    # Everything retained here is a verified static library/header or worker.
    for name in ["cmake-tool", "source", "cpu-build"]:
        path = CACHE / name
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-only", action="store_true")
    parser.add_argument("--model-only", action="store_true")
    parser.add_argument("--print-paths", action="store_true")
    options = parser.parse_args()
    if options.runtime_only and options.model_only:
        parser.error("choose one asset scope")
    if not options.print_paths:
        if not options.model_only:
            prepare_helper()
        if not options.runtime_only:
            download(MODEL_URL, MODEL, MODEL_BYTES, MODEL_SHA256)
    print(json.dumps({"version": VERSION, "helper": str(HELPER), "model": str(MODEL),
                      "modelBytes": MODEL_BYTES, "modelSHA256": MODEL_SHA256,
                      "cpuSourceCommit": SOURCE_COMMIT, "cpuOnly": True}))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Never emit redirect URLs, arbitrary request contents or audio.
        print("LOCAL_WAKE_SETUP_ERROR " + type(error).__name__, file=sys.stderr)
        sys.exit(1)

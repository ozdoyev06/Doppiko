"""Install the pinned MIT-licensed desktop driver into a generated app bundle."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

VERSION = "0.54.0"
SHA256 = "c0ddcf71381ec4b745703694c2cd19812d2938b8a095cbccac994d8d2dc4893d"
URL = (f"https://github.com/trycua/cua/releases/download/cua-driver-rs-v{VERSION}/"
       f"cua-driver-rs-{VERSION}-darwin-universal-binary.tar.gz")


def verified(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == SHA256


def install(output, architecture):
    cache = Path(__file__).resolve().parents[1] / ".build"
    cache.mkdir(exist_ok=True)
    archive = cache / f"cua-{VERSION}-universal.tar.gz"
    with tempfile.TemporaryDirectory(dir=cache) as temporary:
        temp = Path(temporary)
        if not archive.exists() or not verified(archive):
            with urllib.request.urlopen(URL, timeout=90) as remote, (temp / "release").open("wb") as local:
                shutil.copyfileobj(remote, local)
            if not verified(temp / "release"):
                raise ValueError("Cua Driver release checksum mismatch")
            os.replace(temp / "release", archive)
        with tarfile.open(archive, "r:gz") as bundle:
            member = bundle.getmember("cua-driver")
            if not member.isfile():
                raise ValueError("Cua Driver executable is missing")
            with bundle.extractfile(member) as source, (temp / "universal").open("wb") as target:
                shutil.copyfileobj(source, target)
        subprocess.run(["/usr/bin/lipo", str(temp / "universal"), "-thin", architecture,
                        "-output", str(temp / "cua-driver")], check=True)
        (temp / "cua-driver").chmod(0o755)
        output.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(temp / "cua-driver", output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=platform.machine())
    args = parser.parse_args()
    install(args.output, args.arch)

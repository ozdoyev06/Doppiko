"""Install the pinned MIT-licensed desktop driver into a generated app bundle."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import struct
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
        # The pinned release is a FAT_MAGIC Mach-O. Stream just the requested
        # slice to staging instead of materializing two extra executable copies.
        output.parent.mkdir(parents=True, exist_ok=True)
        cpu_type = {"arm64": 0x0100000C, "x86_64": 0x01000007}[architecture]
        with tarfile.open(archive, "r:gz") as bundle:
            member = bundle.getmember("cua-driver")
            if not member.isfile():
                raise ValueError("Cua Driver executable is missing")
            with bundle.extractfile(member) as source:
                magic, count = struct.unpack(">II", source.read(8))
                if magic != 0xCAFEBABE or count != 2:
                    raise ValueError("Unexpected Cua Driver executable format")
                slices = [struct.unpack(">IIIII", source.read(20)) for _ in range(count)]
                _, _, offset, size, _ = next(row for row in slices if row[0] == cpu_type)
                if offset < source.tell() or size == 0 or offset + size > member.size:
                    raise ValueError("Invalid Cua Driver architecture slice")
                source.seek(offset)
                with tempfile.TemporaryDirectory(dir=output.parent) as stage:
                    binary = Path(stage) / "cua-driver"
                    with binary.open("wb") as target:
                        remaining = size
                        while remaining:
                            chunk = source.read(min(remaining, 1024 * 1024))
                            if not chunk:
                                raise EOFError("Truncated Cua Driver binary")
                            target.write(chunk)
                            remaining -= len(chunk)
                    binary.chmod(0o755)
                    os.replace(binary, output)



if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=platform.machine())
    args = parser.parse_args()
    install(args.output, args.arch)

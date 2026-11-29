"""Install checksum-pinned upstream binaries for the current macOS architecture."""
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile

VERSION = "1.3.1"
DIGESTS = {
    "aarch64": "9b7b7cfc74892eab46c2c85d6cb7dc4863bf8dab0a222cfcfb8ae4604c69c86c",
    "x86_64": "469da10cfb68928c58caff88b92b30526e0ca895ac06bc86b7f533b1d9b309b3",
}


def install(destination):
    arch = {"arm64": "aarch64", "x86_64": "x86_64"}[platform.machine()]
    archive = Path(__file__).resolve().parents[1] / ".build" / f"agent-desktop-v{VERSION}-{arch}-apple-darwin.tar.gz"
    archive.parent.mkdir(exist_ok=True)
    def verified(path):
        return path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == DIGESTS[arch]

    with tempfile.TemporaryDirectory(dir=archive.parent) as temporary:
        stage = Path(temporary)
        if not verified(archive):
            url = f"https://github.com/vercel-labs/agent-desktop/releases/download/v{VERSION}/{archive.name}"
            download = stage / "download"
            subprocess.run(["/usr/bin/curl", "-fsSL", "--retry", "3", "--max-time", "300", "-o", str(download), url], check=True)
            if not verified(download):
                raise ValueError("agent-desktop release checksum mismatch")
            os.replace(download, archive)
        with tarfile.open(archive) as bundle:
            for name in ("agent-desktop", "agent-desktop-macos-helper"):
                entry = bundle.getmember(name)
                if not entry.isfile():
                    raise ValueError(f"Expected executable: {name}")
                with bundle.extractfile(entry) as source, (stage / name).open("wb") as output:
                    shutil.copyfileobj(source, output)
                (stage / name).chmod(0o755)
                os.replace(stage / name, destination / name)


if __name__ == "__main__":
    install(Path(sys.argv[1]))

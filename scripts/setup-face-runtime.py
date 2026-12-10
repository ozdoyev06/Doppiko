#!/usr/bin/env python3
"""Install optional local face models for the current Mac user."""
import hashlib
import os
import pathlib
import subprocess
import sys
import tempfile
import urllib.request

REVISION = "48b10fa505aeb51fbd127fc60a5c660040e823b7"
MODELS = {
    "yunet": ("face_detection_yunet/face_detection_yunet_2023mar.onnx",
              "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"),
    "sface": ("face_recognition_sface/face_recognition_sface_2021dec_int8.onnx",
              "2b0e941e6f16cc048c20aee0c8e31f569118f65d702914540f7bfdc14048d78a"),
}
root = pathlib.Path.home() / "Library/Application Support/Doppiko/FaceRuntime"
root.mkdir(mode=0o700, parents=True, exist_ok=True)

for name, (path, expected) in MODELS.items():
    destination = root / (name + ".onnx")
    if destination.exists() and hashlib.sha256(destination.read_bytes()).hexdigest() == expected:
        continue
    url = f"https://media.githubusercontent.com/media/opencv/opencv_zoo/{REVISION}/models/{path}"
    with urllib.request.urlopen(url, timeout=30) as response:
        payload = response.read(11_000_001)
    if hashlib.sha256(payload).hexdigest() != expected:
        raise SystemExit(f"Checksum mismatch for {name}.")
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as file:
        file.write(payload)
    pathlib.Path(file.name).replace(destination)

if not (root / "python/cv2").exists() or not (root / "python/numpy").exists():
    subprocess.run([sys.executable, "-m", "pip", "install", "--disable-pip-version-check",
                    "--no-cache-dir", "--only-binary=:all:", "--target", str(root / "python"),
                    "numpy==1.26.4", "opencv-python-headless==4.10.0.84"], check=True)

env = dict(os.environ, PYTHONPATH=str(root / "python"), PYTHONNOUSERSITE="1")
subprocess.run([sys.executable, "-c", "import cv2, numpy; print('Local face runtime ready')"], env=env, check=True)
(root / "interpreter").write_text(sys.executable, encoding="utf-8")

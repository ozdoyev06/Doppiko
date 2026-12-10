"""One frame in, one embedding out. No retained inputs or network operations."""
import json
import pathlib
import sys

import cv2
import numpy as np

root = pathlib.Path(sys.argv[1])
cv2.setNumThreads(1)
raw = sys.stdin.buffer.read(2_000_001)
if len(raw) > 2_000_000:
    print(json.dumps({"error": "Camera frame is too large."}))
    sys.exit()

image = cv2.imdecode(np.frombuffer(raw, dtype=np.uint8), cv2.IMREAD_COLOR)
if image is None:
    print(json.dumps({"error": "Could not read the camera frame."}))
    sys.exit()

height, width = image.shape[:2]
detector = cv2.FaceDetectorYN.create(str(root / "yunet.onnx"), "", (width, height), 0.90, 0.3, 32)
_, faces = detector.detect(image)
if faces is None or len(faces) != 1:
    print(json.dumps({"error": "One person must face the camera in good light."}))
    sys.exit()

face = faces[0]
if min(face[2], face[3]) < 75:
    print(json.dumps({"error": "Move closer to the camera."}))
    sys.exit()

recognizer = cv2.FaceRecognizerSF.create(str(root / "sface.onnx"), "")
feature = recognizer.feature(recognizer.alignCrop(image, face)).flatten()
size = float(np.linalg.norm(feature))
if feature.size != 128 or not np.isfinite(size) or size <= 0:
    print(json.dumps({"error": "The model could not read this face."}))
else:
    print(json.dumps({"embedding": (feature / size).tolist()}, allow_nan=False))

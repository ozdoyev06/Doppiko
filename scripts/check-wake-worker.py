#!/usr/bin/env python3
"""Offline CPU-worker regression with generated speech; no mic, network or API.

Requires an already built worker/model. macOS Milena generates temporary known
fixtures unless --fixtures points to an existing directory of those WAV files.
"""
import argparse
import array
import base64
import json
import math
from pathlib import Path
import random
import selectors
import subprocess
import tempfile
import time
import uuid
import wave

ROOT = Path(__file__).resolve().parent.parent
PHRASES = {"name": "Доппико", "command": "Доппико открой калькулятор",
           "negative": "Покажи мне красивую фотографию",
           "near-negative": "Дополнительные возможности доступны"}


def packed(values):
    samples = array.array("h", (max(-32768, min(32767, round(value))) for value in values))
    if __import__("sys").byteorder != "little":
        samples.byteswap()
    return samples.tobytes()


def fixtures(directory, generate):
    result = {}
    for name, text in PHRASES.items():
        wav = directory / (name + ".wav")
        if generate:
            aiff = directory / (name + ".aiff")
            subprocess.run(["/usr/bin/say", "-v", "Milena", "-r", "165", "-o", str(aiff), text], check=True)
            subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", str(aiff), str(wav)], check=True)
        with wave.open(str(wav), "rb") as source:
            assert (source.getnchannels(), source.getsampwidth(), source.getframerate()) == (1, 2, 24000)
            result[name] = bytes(9600) + source.readframes(source.getnframes()) + bytes(19200)
    return result


def run(args, speech):
    cases = []
    for name, data in speech.items():
        for duration in (0.5, 0.75, 1, 1.5, 2, 3):
            cases.append((f"{name}-{duration}s", data[:int(duration * 48000)], name in ("name", "command"), False))
    rng = random.Random(43092)
    count = 72000
    for amplitude in (80, 1200, 12000):
        noise = packed(rng.gauss(0, amplitude) for _ in range(count))
        cases.append((f"steady-noise-{amplitude}", noise, False, True))
        cases.append((f"noise-with-quiet-tail-{amplitude}", noise[:96000] + bytes(48000), False, True))
    cases += [("silence", bytes(144000), False, True),
              ("dc", packed([9000] * count), False, True),
              ("dc-with-quiet-tail", packed([9000] * 48000) + bytes(48000), False, True),
              ("tone", packed(math.sin(n * 2 * math.pi * 440 / 24000) * 5000 for n in range(count)), False, True),
              ("chord", packed(1400 * sum(math.sin(n * 2 * math.pi * f / 24000) for f in (220, 277, 330, 440)) for n in range(count)), False, True)]
    for name in ("name", "command"):
        data = (speech[name] + bytes(144000))[:144000]
        samples = array.array("h"); samples.frombytes(data)
        cases.append((name + "-quiet", packed(value * 0.1 for value in samples), True, False))
        cases.append((name + "-room-noise", packed(value + rng.gauss(0, 300) for value in samples), True, False))
    process = subprocess.Popen([str(args.helper), "--model", str(args.model), "--language", "ru"],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    selector = selectors.DefaultSelector(); selector.register(process.stdout, selectors.EVENT_READ)
    def receive():
        if not selector.select(12):
            raise RuntimeError("local_worker_timeout")
        line = process.stdout.readline()
        if not line:
            raise RuntimeError("local_worker_exited")
        return json.loads(line)
    failures = []; timings = []
    try:
        ready = receive()
        assert ready.get("event") == "ready" and ready.get("networkUsed") is False
        for index, (name, pcm, expected, reject) in enumerate(cases):
            identifier = str(uuid.uuid4())
            request = {"id": identifier, "sampleRate": 24000, "firstSample": index * 72000,
                       "pcm16": base64.b64encode(pcm).decode()}
            start = time.monotonic()
            process.stdin.write((json.dumps(request) + "\n").encode()); process.stdin.flush()
            result = receive(); timings.append((time.monotonic() - start) * 1000)
            valid = result.get("event") == "result" and result.get("id") == identifier
            valid = valid and result.get("recognized") is expected
            if reject:
                valid = valid and result.get("acousticRejected") is True
                valid = valid and result.get("hasWords") is False and result.get("hasCommandWords") is False
            if name in ("command-3s", "command-quiet", "command-room-noise"):
                valid = valid and result.get("hasCommandWords") is True
            if name in ("name-3s", "name-quiet", "name-room-noise"):
                valid = valid and result.get("hasCommandWords") is False
            if not valid:
                failures.append({"case": name, "result": result})
    finally:
        process.stdin.close()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.terminate(); process.wait(timeout=3)
        selector.close()
    report = {"passed": not failures, "cases": len(cases), "failures": failures,
              "maxRoundTripMs": max(timings, default=0), "apiRequests": 0,
              "networkUsed": False, "microphoneUsed": False, "userAudioRetained": False}
    print(json.dumps(report, ensure_ascii=False, indent=2))
    return 0 if report["passed"] else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, default=ROOT / ".build/wake-runtime/1.8.3/DoppikoWakeHelper")
    parser.add_argument("--model", type=Path, default=Path.home() / "Library/Application Support/Doppiko/Voice/ggml-tiny-q5_1.bin")
    parser.add_argument("--fixtures", type=Path)
    args = parser.parse_args()
    if args.fixtures:
        return run(args, fixtures(args.fixtures, False))
    with tempfile.TemporaryDirectory(prefix="doppiko-offline-wake-") as directory:
        return run(args, fixtures(Path(directory), True))


if __name__ == "__main__":
    raise SystemExit(main())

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
           "fast-name": "Доппико", "slow-name": "Доппико",
           "negative": "Покажи мне красивую фотографию",
           "near-negative": "Дополнительные возможности доступны",
           "dopusti": "Допустим", "topik": "Топик", "do-pika": "До пика осталось немного",
           "do-pekina": "До Пекина далеко", "dopolni": "Дополни этот текст",
           "kopilka": "Копилка", "domik": "Домик", "optika": "Оптика", "doping": "Допинг",
           "tropiki": "Тропики", "dom-kino": "Дом кино", "doppio": "Доппио",
           "davai": "Давай откроем калькулятор", "podpishi": "Подпиши документы",
           "phone": "Позвони мне завтра утром", "music-words": "Сейчас будет музыка",
           "english": "Open the calculator please", "no-name-command": "Открой калькулятор",
           "thanks": "Спасибо за просмотр"}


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
            voice = "Samantha" if name == "english" else "Milena"
            rate = {"fast-name": "220", "slow-name": "120"}.get(name, "165")
            subprocess.run(["/usr/bin/say", "-v", voice, "-r", rate, "-o", str(aiff), text], check=True)
            subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", str(aiff), str(wav)], check=True)
        with wave.open(str(wav), "rb") as source:
            assert (source.getnchannels(), source.getsampwidth(), source.getframerate()) == (1, 2, 24000)
            result[name] = bytes(9600) + source.readframes(source.getnframes()) + bytes(19200)
    return result


def run(args, speech):
    cases = []
    for name in ("name", "command", "negative", "near-negative"):
        data = speech[name]
        for duration in (0.5, 0.75, 1, 1.5, 2, 3):
            cases.append((f"{name}-{duration}s", data[:int(duration * 48000)], name in ("name", "command"), False))
    for name, data in speech.items():
        if name not in ("name", "command", "negative", "near-negative"):
            cases.append((name, data[:144000], name in ("fast-name", "slow-name"), False))
    for name in ("do-pika", "domik", "doping"):
        for duration in (0.75, 1.5):
            cases.append((f"{name}-{duration}s", speech[name][:int(duration * 48000)], False, False))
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
    cases += [
        ("modulated-noise", packed(rng.gauss(0, 1400) * (0.4 + 0.6 * math.sin(n * 2 * math.pi * 2.3 / 24000) ** 2)
                                  for n in range(count)), False, False),
        ("music-sequence", packed(1800 * sum(math.sin(n * 2 * math.pi * f / 24000)
                                            for f in ([220, 277, 330] if (n // 6000) % 2 else [247, 294, 370]))
                                  * (0.5 + 0.5 * math.sin(n * 2 * math.pi * 2 / 24000) ** 2)
                                  for n in range(count)), False, False),
        ("chirp", packed(5000 * math.sin(2 * math.pi * (180 * n / 24000 + 200 * (n / 24000) ** 2))
                          * (0.3 + 0.7 * math.sin(n * 2 * math.pi / 24000) ** 2) for n in range(count)), False, False),
        ("impulses", packed(rng.gauss(0, 5000) if n % 6000 < 500 else 0 for n in range(count)), False, False)]
    for name in ("name", "command", "fast-name", "slow-name"):
        data = (speech[name] + bytes(144000))[:144000]
        samples = array.array("h"); samples.frombytes(data)
        cases.append((name + "-quiet", packed(value * 0.1 for value in samples), True, False))
        cases.append((name + "-room-noise", packed(value + rng.gauss(0, 300) for value in samples), True, False))
    for name in ("name", "command", "fast-name", "slow-name"):
        for padding in (0.6, 1.4):
            data = (bytes(int(padding * 48000)) + speech[name] + bytes(144000))[:144000]
            samples = array.array("h"); samples.frombytes(data)
            for gain in (1, 0.1):
                cases.append((f"{name}-offset-{padding}-gain-{gain}", packed(value * gain for value in samples), True, False))
    process = subprocess.Popen([str(args.helper), "--model", str(args.model), "--language", "ru"],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    selector = selectors.DefaultSelector(); selector.register(process.stdout, selectors.EVENT_READ)
    def receive():
        if not selector.select(15):
            raise RuntimeError("local_worker_timeout")
        line = process.stdout.readline()
        if not line:
            raise RuntimeError("local_worker_exited")
        return json.loads(line)
    failures = []; timings = []; positive_scores = []; negative_scores = []; compute = []; early_candidates = []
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
            compute.append(result.get("computeMs", 0))
            (positive_scores if expected else negative_scores).append(result.get("confidence", 0))
            valid = result.get("event") == "result" and result.get("id") == identifier
            # Live activation requires a quiet speech tail or following command
            # words. An ongoing truncated near-word may yield a name candidate;
            # it must never activate on that candidate alone.
            quiet_tail = len(pcm) >= 12000 and not any(pcm[-12000:])
            partial_near_word = name in {f"{near}-{duration}s" for near in ("do-pika", "domik", "doping")
                                       for duration in (0.75, 1.5)}
            early_candidate = (partial_near_word and not expected and result.get("recognized") is True and
                               not quiet_tail and result.get("hasCommandWords") is False)
            if early_candidate:
                early_candidates.append(name)
            valid = valid and (result.get("recognized") is expected or early_candidate)
            if reject:
                valid = valid and result.get("acousticRejected") is True
                valid = valid and result.get("hasWords") is False and result.get("hasCommandWords") is False
            if name in ("command-3s", "command-quiet", "command-room-noise"):
                valid = valid and result.get("hasCommandWords") is True
                word_start = result.get("lastWordStartSample"); wake_end = result.get("keywordEndSample")
                valid = valid and isinstance(word_start, int) and isinstance(wake_end, int)
                if isinstance(word_start, int) and isinstance(wake_end, int):
                    valid = valid and word_start >= wake_end - 480
                    valid = valid and result.get("speechEndSample", 0) > max(word_start, wake_end + 2400)
            if name in ("name-3s", "name-quiet", "name-room-noise"):
                valid = valid and result.get("hasCommandWords") is False
            if result.get("recognized"):
                onset = result.get("keywordStartSample"); end = result.get("keywordEndSample")
                valid = valid and isinstance(onset, int) and request["firstSample"] <= onset < end <= request["firstSample"] + len(pcm) // 2
            if result.get("hasWords") and result.get("lastWordStartSample") is not None:
                valid = valid and request["firstSample"] <= result["lastWordStartSample"] < result["speechEndSample"]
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
              "positiveCases": sum(expected for _, _, expected, _ in cases),
              "negativeCases": sum(not expected for _, _, expected, _ in cases),
              "unconfirmedEarlyCandidates": early_candidates,
              "maxRoundTripMs": max(timings, default=0), "maxComputeMs": max(compute, default=0),
              "medianRoundTripMs": sorted(timings)[len(timings) // 2] if timings else 0,
              "minimumPositiveConfidence": min(positive_scores, default=0),
              "maximumNegativeConfidence": max(negative_scores, default=0), "apiRequests": 0,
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

#!/usr/bin/env python3
"""Generate isolated spoken words with independently known sample boundaries."""
from pathlib import Path
import json
import struct
import subprocess
import sys
import wave

root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)
output, reference = [], []
for index, word in enumerate(["Monday", "garden", "meeting", "Saturday", "flowers"]):
    aiff, wav = root / f"word-{index}.aiff", root / f"word-{index}.wav"
    subprocess.run(["say", "-v", "Samantha", "-r", "165", "-o", str(aiff), word], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav)], check=True)
    with wave.open(str(wav)) as audio:
        samples = list(struct.unpack("<" + "h" * audio.getnframes(), audio.readframes(audio.getnframes())))
    threshold = max(120, max(map(abs, samples)) * 0.015)
    voiced = [i for i, sample in enumerate(samples) if abs(sample) > threshold]
    trimmed = samples[max(0, voiced[0] - 160):min(len(samples), voiced[-1] + 160)]
    output += [0] * 8000
    start = len(output) / 16000
    output += trimmed
    reference.append(dict(text=word, start=start, end=len(output) / 16000))
output += [0] * 8000
with wave.open(str(root / "word-boundaries.wav"), "w") as audio:
    audio.setnchannels(1)
    audio.setsampwidth(2)
    audio.setframerate(16000)
    audio.writeframes(struct.pack("<" + "h" * len(output), *output))
(root / "word-boundaries-reference.json").write_text(json.dumps(reference, indent=2))

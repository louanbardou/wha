#!/usr/bin/env python3
"""Writes src/resample_table.h: Kaiser windowed sinc, 125 phases, Q14."""
from pathlib import Path
import math

TAPS, PHASES, BETA = 12, 125, 5.0

def i0(x):
    term = total = 1.0
    for k in range(1, 40):
        term *= (x / (2 * k)) ** 2
        total += term
    return total

rows = []
for p in range(PHASES):
    h = []
    for j in range(TAPS):
        t = j - TAPS / 2 + 1 - p / PHASES  # distance from the wanted instant
        sinc = 1.0 if t == 0 else math.sin(math.pi * t) / (math.pi * t)
        r = t / (TAPS / 2)
        h.append(sinc * i0(BETA * math.sqrt(max(1 - r * r, 0))) / i0(BETA))
    q = [round(v * 16384 / sum(h)) for v in h]
    q[max(range(TAPS), key=lambda j: q[j])] += 16384 - sum(q)  # unity gain at DC
    rows.append("\t{" + ", ".join(map(str, q)) + "},")
text = ("/* Made by gen_resample.py: do not edit. */\n"
        f"static const int16_t RESAMPLE[{PHASES}][{TAPS}] = {{\n" + "\n".join(rows) + "\n};\n")
(Path(__file__).parent / "src/resample_table.h").write_text(text)

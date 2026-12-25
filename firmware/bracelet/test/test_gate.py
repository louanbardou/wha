#!/usr/bin/env python3
"""Synthetic scenarios for the gate. Run after building test/gate_wav."""
import subprocess, sys
import numpy as np
exe = sys.argv[1]; rng = np.random.default_rng(1); R = 16000
def db(x): return 10 ** (x / 20) * 32768
def noise(s, level): return rng.normal(0, db(level), int(s * R))
def bursts(s, level, base):
    """speech-like: 200 ms bursts separated by 100 ms pauses"""
    x = noise(s, base); t = 0
    while t + 0.2 < s:
        i = int(t * R); n = int(0.2 * R)
        x[i:i + n] += np.sin(2 * np.pi * 300 * np.arange(n) / R) * db(level) * 1.41; t += 0.3
    return x
def run(x):
    p = subprocess.run([exe], input=np.clip(x, -32768, 32767).astype("<i2").tobytes(), capture_output=True, check=True)
    return np.array([[int(v) for v in l.split()] for l in p.stdout.decode().splitlines()])
def share(out, a, b): fa, fb = int(a * R / 320), int(b * R / 320); return out[fa:fb, 0].mean()
ok = True
def check(name, value, cond):
    global ok; ok &= bool(cond); print(f"  {'ok ' if cond else 'KO '} {name}: {value:.0%}")
o = run(noise(60, -60)); check("steady silence for 60 s, share kept", share(o, 1, 60), share(o, 1, 60) < 0.01)
x = noise(30, -60); x[:2400] = noise(0.15, -20); o = run(x)
check("microphone power-on noise, share kept afterwards", share(o, 1.5, 30), share(o, 1.5, 30) < 0.01)
x = np.concatenate([noise(20, -60), bursts(10, -40, -60), noise(20, -60)]); o = run(x)
check("simulated speech, share kept", share(o, 20, 30), share(o, 20, 30) > 0.999)
check("1 s before the speech kept (pre-roll)", share(o, 19.1, 20), share(o, 19.1, 20) > 0.99)
check("back to silence after the hang time", share(o, 36, 50), share(o, 36, 50) < 0.01)
for name, burst in (("0.1 s clap", noise(0.1, -20)), ("1.5 s noise", noise(1.5, -35)), ("two knocks 1.4 s apart", np.concatenate([noise(0.2, -25), noise(1.4, -60), noise(0.2, -25)]))):
    x = np.concatenate([noise(20, -60), burst, noise(15, -60)]); o = run(x)
    check(f"{name}: nothing sent", share(o, 1, len(x) / R), share(o, 1, len(x) / R) == 0)
x = np.concatenate([noise(20, -60), bursts(1.0, -40, -60), noise(15, -60)]); o = run(x)
check("isolated 1 s word: also ignored (accepted limit)", share(o, 19, 24), share(o, 19, 24) == 0)
x = np.concatenate([noise(20, -60), bursts(3.0, -40, -60), noise(15, -60)]); o = run(x)
check("3 s sentence: kept from 1 s before its start", share(o, 19.1, 23), share(o, 19.1, 23) > 0.99)
wavy = np.concatenate([noise(0.5, -60 + float(v)) for v in rng.uniform(-2.5, 2.5, 120)]); o = run(wavy)
check("ambient noise varying by +/-2.5 dB for 60 s, share kept", share(o, 2, 60), share(o, 2, 60) < 0.01)
wavy = np.concatenate([noise(0.5, -60 + float(v)) for v in rng.uniform(-2.5, 2.5, 120)]); o = run(wavy)
check("ambient noise varying by +/-2.5 dB for 60 s, share kept", share(o, 2, 60), share(o, 2, 60) < 0.01)
x = np.concatenate([noise(20, -60), noise(60, -45)]); o = run(x)
check("new constant noise absorbed (after 15 s)", share(o, 35, 80), share(o, 35, 80) < 0.02)
x = np.concatenate([noise(20, -45), bursts(20, -32, -45), noise(10, -45)]); o = run(x)
check("speech above loud noise", share(o, 20, 40), share(o, 20, 40) > 0.999)
x = np.concatenate([noise(10, -60), bursts(60, -42, -60)]); o = run(x)
check("60 s of continuous speech never cut", share(o, 10, 70), share(o, 10, 70) > 0.999)
x = np.concatenate([noise(10, -60), bursts(6, -40, -60), noise(2.5, -60), bursts(6, -40, -60)]); o = run(x)
check("2.5 s pause in the middle of a conversation kept", share(o, 16, 18.5), share(o, 16, 18.5) > 0.999)
print("OK" if ok else "FAILED"); sys.exit(0 if ok else 1)

#!/usr/bin/env python3
"""Capture the mic_test stream, locate the 24-bit sample in each WS period, save WAV.

  capture_mic.py [--seconds 10] [--gain-db 0]
  capture_mic.py --selftest
"""
import argparse, glob, struct, sys, time, wave
from pathlib import Path
import numpy as np

MAGIC, PAYLOAD = b"MIC1", 2048
NOMINAL_FS = 32e6 / 31 / 64


def parse(stream):
    """Return (payloads, lost_blocks, device_dropped)."""
    out, i, last, lost, dropped = [], 0, None, 0, 0
    while True:
        i = stream.find(MAGIC, i)
        if i < 0 or i + 12 + PAYLOAD > len(stream):
            break
        seq, dropped = struct.unpack_from("<II", stream, i + 4)
        if last is not None:
            lost += max(seq - last - 1, 0)
        last = seq
        out.append(stream[i + 12:i + 12 + PAYLOAD])
        i += 12 + PAYLOAD
    return out, lost, dropped


def decode(raw):
    """int16 words -> MSB-first bit stream -> find where the 24-bit slot starts."""
    words = np.frombuffer(raw, dtype="<u2")
    bits = np.unpackbits(words.byteswap().view(np.uint8))
    bits = bits[: len(bits) // 64 * 64].reshape(-1, 64)
    occupancy = bits.mean(axis=0)
    # The 24-bit window (circular) holding the most ones; the rest is tri-state.
    ext = np.concatenate([occupancy, occupancy])
    sums = np.array([ext[s:s + 24].sum() for s in range(64)])
    best = np.flatnonzero(sums >= sums.max() - 1e-9)
    # Among ties, the MSB is the first position that is ever set.
    start = next((s for s in best if occupancy[s] > 0), best[0])
    flat = bits.ravel()[start:]
    flat = flat[: len(flat) // 64 * 64].reshape(-1, 64)[:, :24].astype(np.int32)
    value = flat @ (1 << np.arange(23, -1, -1))
    value = np.where(value >= 1 << 23, value - (1 << 24), value)
    outside = (sum(occupancy) - ext[start:start + 24].sum()) / 40
    return value, int(start), occupancy, float(outside)


def write_wav(path, samples24, gain_db):
    x = samples24.astype(np.float64) / 256 * 10 ** (gain_db / 20)
    clipped = float(np.mean(np.abs(x) > 32767))
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(round(NOMINAL_FS))
        w.writeframes(np.clip(np.round(x), -32768, 32767).astype("<i2").tobytes())
    return clipped


def selftest():
    n = 4000
    ref = (np.sin(np.arange(n) * 2 * np.pi * 440 / NOMINAL_FS) * 2e5).astype(np.int32)
    ref[::7] += 3
    for offset in (0, 1, 17, 33, 49):
        bits = np.zeros((n, 64), np.uint8)
        bits[:, :24] = ((ref[:, None] & 0xFFFFFF) >> np.arange(23, -1, -1)) & 1
        flat = np.roll(bits.ravel(), offset)
        raw = np.packbits(flat).view("<u2").byteswap().tobytes()
        value, start, _, _ = decode(raw)
        assert start == offset, (offset, start)
        skip = 1 if offset else 0
        assert np.array_equal(value[skip:n - 1], ref[skip:n - 1]), offset
    block = MAGIC + struct.pack("<II", 0, 0) + bytes(PAYLOAD)
    block2 = MAGIC + struct.pack("<II", 3, 0) + bytes(PAYLOAD)
    assert parse(b"junk" + block + block2)[1] == 2
    print("selftest OK (5 bit alignments, lost-block count)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=10)
    ap.add_argument("--gain-db", type=float, default=0)
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    import serial
    ports = glob.glob("/dev/cu.usbmodem*")
    for port in sorted(ports, reverse=True):  # the board exposes two CDC ports
        buf = bytearray()
        s = serial.Serial(port, 115200, timeout=0.2)
        s.dtr = True
        deadline = time.time() + 4
        while not buf and time.time() < deadline:
            buf += s.read(4096)
        if buf:
            break
        s.close()
    else:
        sys.exit(f"no data on {ports}: the I2S capture did not start (no clock or no interrupt)")
    with s:
        t0, n0 = time.time(), len(buf)
        while time.time() - t0 < a.seconds:
            buf += s.read(max(s.in_waiting, 4096))
        elapsed, received = time.time() - t0, len(buf) - n0
    blocks, lost, dropped = parse(bytes(buf))
    if not blocks:
        sys.exit("data received but no valid block")
    value, start, occ, outside = decode(b"".join(blocks))
    value = value[int(0.2 * NOMINAL_FS):]  # microphone start-up
    ac = value - value.mean()
    db = lambda v: 20 * np.log10(max(v, 1) / (1 << 23))
    stamp = time.strftime("%Y%m%d-%H%M%S")
    out = Path(__file__).resolve().parent.parent / "recordings" / f"ics-{stamp}.wav"
    out.parent.mkdir(exist_ok=True)
    clipped = write_wav(out, ac, a.gain_db)
    (out.with_suffix(".raw")).write_bytes(b"".join(blocks))
    rate = received / (12 + PAYLOAD) * 256 / elapsed
    print(f"blocks {len(blocks)}, lost {lost}, dropped on board {dropped}")
    print(f"rate seen by host ~{rate:.0f} Hz (expected {NOMINAL_FS:.0f}; rough)")
    print(f"MSB at bit {start}/64; ones outside the 24-bit slot: {outside:.4f}")
    print("bit occupancy:", " ".join(f"{int(v * 9 + .5)}" for v in occ))
    print(f"mean {value.mean():.0f}, RMS {db(np.sqrt(np.mean(ac**2))):.1f} dBFS, "
          f"peak {db(np.abs(ac).max()):.1f} dBFS, distinct values {len(np.unique(value))}")
    print(f"WAV: {out} (gain {a.gain_db:+.0f} dB, clipped {clipped:.4%})")


if __name__ == "__main__":
    main()

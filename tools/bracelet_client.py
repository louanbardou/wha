#!/usr/bin/env python3
"""Bench client for firmware/bracelet. Audio is only checked, not saved (unless DUMP_PCM names a file).
Steps: start  live:N  off:N (disconnect N s)  drain  stop  gate:0|1  view:0|1  say (macOS)
e.g. bracelet_client.py start live:8 off:30 drain live:5 stop"""
import asyncio, ctypes as C, ctypes.util, os, struct, sys, time
from bleak import BleakClient, BleakScanner

SERVICE = "73af9c72-93fd-4c1d-9084-67e9297d4ce6"
AUDIO = "2c7a5e10-6b1f-4f0e-9a43-5d1c8e7b2a01"
CONTROL = "2c7a5e10-6b1f-4f0e-9a43-5d1c8e7b2a02"
H = struct.Struct("<IIIBBHHHI"); FPS = 32e6 / 31 / 64 / 320

lib = C.CDLL(ctypes.util.find_library("opus") or "/opt/homebrew/lib/libopus.dylib")
lib.opus_decoder_create.restype = C.c_void_p
lib.opus_decode.argtypes = [C.c_void_p, C.c_char_p, C.c_int32, C.POINTER(C.c_int16), C.c_int, C.c_int]


class State:
    expected = None; frames = 0; dups = 0; gaps = 0; bad = 0; bytes = 0; mtu = 0
    flags = 0; backlog = 0; max_backlog = 0; dropped = 0; misaligned = 0; encode = 0
    last = None; sessions = {}; heard = 0.0; ack = None; kept = []; levels = []


st = State()
err = C.c_int(); decoder = lib.opus_decoder_create(16000, 1, C.byref(err)); pcm = (C.c_int16 * 320)()


def on_packet(_, data):
    data = bytes(data)
    session, seq, index, flags, count, enc, dropped, mis, backlog = H.unpack_from(data)
    st.heard = time.time(); st.flags = flags; st.backlog = backlog; st.dropped = dropped
    st.misaligned = mis; st.encode = max(st.encode, enc); st.max_backlog = max(st.max_backlog, backlog)
    off = H.size
    if flags & 128:
        st.levels.append(tuple(-b for b in data[off:off + 3])); off += 3
    for k in range(count):
        n = data[off]; opus = data[off + 1:off + 1 + n]; off += 1 + n
        s = seq + k
        if st.expected is not None and s < st.expected:
            st.dups += 1; continue
        if st.expected is not None and s > st.expected:
            st.gaps += s - st.expected
        st.expected = s + 1
        info = st.sessions.setdefault(session, {"next": 0, "n": 0, "holes": 0})
        info["holes"] += max(index + k - info["next"], 0)
        info["next"] = index + k + 1; info["n"] += 1
        st.kept.append((session, index + k))
        st.frames += 1; st.bytes += n; st.ack = (session, s)
        if lib.opus_decode(decoder, opus, len(opus), pcm, 320, 0) != 320:
            st.bad += 1
        elif os.environ.get("DUMP_PCM"):  # tuning only, delete afterwards
            open(os.environ["DUMP_PCM"], "ab").write(bytes(pcm))


async def connect():
    dev = await BleakScanner.find_device_by_filter(
        lambda d, a: SERVICE in [u.lower() for u in a.service_uuids], timeout=25)
    if not dev:
        sys.exit("bracelet not found (is another device connected to it?)")
    c = BleakClient(dev); await c.connect()
    await c.start_notify(AUDIO, on_packet)
    st.mtu = c.mtu_size
    return c


async def command(c, op, session=0, seq=0):
    await c.write_gatt_char(CONTROL, struct.pack("<BII", op, session, seq), response=True)


async def acker(box):
    sent = None
    while True:
        await asyncio.sleep(1)
        c = box.get("c")
        if c and c.is_connected and st.ack and st.ack != sent:
            try:
                await command(c, 3, *st.ack); sent = st.ack
            except Exception:
                pass


async def main(steps):
    box = {"c": await connect()}
    task = asyncio.create_task(acker(box))
    t_start = t_stop = None
    await asyncio.sleep(1.5)
    print(f"connected, MTU {st.mtu}; board: recording={bool(st.flags & 1)} backlog={st.backlog}")
    for step in steps:
        name, _, arg = step.partition(":")
        if name == "start":
            await command(box["c"], 1, int(time.time())); t_start = time.time()
        elif name == "gate":
            await command(box["c"], 4, int(arg))
        elif name == "view":
            await command(box["c"], 5, int(arg))
        elif name == "say":
            # the computer speaks, to give the gate something to open on
            p = await asyncio.create_subprocess_exec("say", "This is a test of the detector. The demonstration is on Thursday at two o'clock. Counting: one, two, three, four, five.")
            print(f"  speech starts at {time.time() - t_start:.1f} s")
            await p.wait()
            print(f"  speech ends at {time.time() - t_start:.1f} s")
        elif name == "live":
            await asyncio.sleep(float(arg))
        elif name == "off":
            await box["c"].disconnect(); box["c"] = None
            await asyncio.sleep(float(arg))
            before = st.frames, st.bytes
            box["c"] = await connect(); await asyncio.sleep(0.3)
            print(f"reconnected after {arg} s: reported backlog {st.backlog} frames, flags {st.flags}")
        elif name in ("drain", "stop"):
            if name == "stop":
                await command(box["c"], 2); t_stop = time.time()
            f0, b0, t0 = st.frames, st.bytes, time.time()
            await asyncio.sleep(1.2)
            while not (st.backlog <= (0 if name == "stop" else 60)) and time.time() - t0 < 900:
                await asyncio.sleep(0.25)
            dt = time.time() - t0
            if st.frames - f0 > 150:
                print(f"{name}: {st.frames - f0} frames in {dt:.1f} s = {(st.frames - f0) / dt / FPS:.1f} x real time, "
                      f"{(st.bytes - b0) / dt / 1000:.1f} kB/s of Opus")
        await asyncio.sleep(0.1)
        print(f"  [{step}] received {st.frames}, backlog {st.backlog}, gaps {st.gaps}, duplicates {st.dups}, flags {st.flags}")
    await asyncio.sleep(1.5)
    task.cancel(); await box["c"].disconnect()
    print(f"TOTAL frames {st.frames} ({st.frames / FPS:.1f} s of audio), gaps {st.gaps}, decode errors {st.bad}, duplicates dropped {st.dups}")
    print(f"max reported backlog {st.max_backlog} frames ({st.max_backlog / FPS:.0f} s); dropped on board {st.dropped}, misaligned {st.misaligned}, max encode time {st.encode / 1000:.1f} ms, flags {st.flags}")
    for s, i in st.sessions.items():
        print(f"session {s}: {i['n']} frames, positions skipped (silence) {i['holes']}")
        spans = []
        for _, x in [k for k in st.kept if k[0] == s]:
            t = x / FPS
            if spans and t - spans[-1][1] < 0.1:
                spans[-1][1] = t
            else:
                spans.append([t, t])
        print("  passages received (s from the start):", ", ".join(f"{a:.1f}-{b:.1f}" for a, b in spans[:20]) or "none")
    if st.levels:
        print(f"live levels received: {len(st.levels)}; latest (level, floor, threshold): {st.levels[-4:]}")
    if t_start and t_stop:
        print(f"expected between start and stop: about {(t_stop - t_start) * FPS:.0f} frames")


asyncio.run(main(sys.argv[1:]))

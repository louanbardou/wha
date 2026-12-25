#!/usr/bin/env python3
"""Synthetic 440 Hz Opus packets with the firmware settings. Format: u16 LE length + bytes."""
import ctypes as C, struct, sys
import numpy as np
lib = C.CDLL("/opt/homebrew/lib/libopus.dylib")
lib.opus_encoder_create.restype = C.c_void_p
lib.opus_encode.argtypes = [C.c_void_p, C.c_char_p, C.c_int, C.c_char_p, C.c_int32]
lib.opus_encoder_ctl.argtypes = [C.c_void_p, C.c_int]  # variadic: fixed arguments only (Apple arm64)
err = C.c_int(); enc = C.c_void_p(lib.opus_encoder_create(16000, 1, 2048, C.byref(err)))  # VOIP
for req, val in ((4002, 24000), (4006, 1), (4010, 1), (4024, 3001), (4036, 16), (4016, 0)):
    assert lib.opus_encoder_ctl(enc, req, C.c_int(val)) == 0
out_file = open(sys.argv[1], "wb")
for i in range(50):
    pcm = (8000 * np.sin(2 * np.pi * 440 * np.arange(i * 320, (i + 1) * 320) / 16000)).astype("<i2").tobytes()
    out = C.create_string_buffer(160)
    n = lib.opus_encode(enc, pcm, 320, out, 160); assert n > 0
    out_file.write(struct.pack("<H", n) + out.raw[:n])

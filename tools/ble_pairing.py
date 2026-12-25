#!/usr/bin/env python3
"""Over USB: 'erase' makes the bracelet forget its paired device and reboot."""
import glob, sys, time, serial
ports = sorted(glob.glob("/dev/cu.usbmodem*"))
if sys.argv[1:] != ["erase"] or not ports:
    sys.exit("usage: ble_pairing.py erase (board plugged in over USB)")
for p in ports:
    try:
        s = serial.Serial(p, 2400, timeout=0.2); time.sleep(0.8); s.close()
    except (OSError, serial.SerialException):
        pass
print("paired device erased, board rebooted")

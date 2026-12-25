#!/usr/bin/env python3
"""Ask the running firmware (1200 baud) to reboot into the XIAO-SENSE disk."""
import glob, os, sys, time, serial
for port in sorted(glob.glob("/dev/cu.usbmodem*"), reverse=True):
    try:
        s = serial.Serial(port, 1200, timeout=0.2); s.dtr = True; time.sleep(0.6); s.close()
    except (OSError, serial.SerialException):
        pass
    for _ in range(40):
        if os.path.exists("/Volumes/XIAO-SENSE/INFO_UF2.TXT"):
            sys.exit(0)
        time.sleep(0.2)
sys.exit("XIAO-SENSE disk did not appear")

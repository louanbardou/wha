#!/usr/bin/env python3
"""flash.py IMAGE.uf2 "USB product name" [--serial]: flash without touching RESET.

The running program is asked to reboot into the XIAO-SENSE disk. A factory board
only opens its serial port then: the image is sent through it (also --serial)."""
import glob, os, struct, subprocess, sys, tempfile, time
img, name = sys.argv[1], sys.argv[2]
serial_only = "--serial" in sys.argv[3:]
disk = "/Volumes/XIAO-SENSE"
here = os.path.dirname(os.path.abspath(__file__))


def usb():
    return subprocess.run(["ioreg", "-p", "IOUSB", "-l", "-w0"], capture_output=True, text=True).stdout


def ihex(uf2):
    data, parts = open(uf2, "rb").read(), {}
    for i in range(0, len(data), 512):
        m0, m1, flags, addr, n = struct.unpack("<5I", data[i:i + 20])
        assert (m0, m1) == (0x0A324655, 0x9E5D5157), "not a UF2 file"
        if not flags & 1:
            parts[addr] = data[i + 32:i + 32 + n]
    start = min(parts)
    assert start == 0x27000, "unexpected start address 0x%X" % start
    body = bytearray(b"\xff" * (max(a + len(b) for a, b in parts.items()) - start))
    for a, b in parts.items():
        body[a - start:a - start + len(b)] = b

    def record(a, kind, payload):
        r = bytes([len(payload), a >> 8 & 255, a & 255, kind]) + payload
        return ":" + (r + bytes([-sum(r) & 255])).hex().upper()
    lines, high = [], None
    for o in range(0, len(body), 16):
        a = start + o
        if a >> 16 != high:
            high = a >> 16
            lines.append(record(0, 4, struct.pack(">H", high)))
        lines.append(record(a & 0xFFFF, 0, bytes(body[o:o + 16])))
    return "\n".join(lines + [":00000001FF"]) + "\n"


def serial_flash():
    ports = sorted(glob.glob("/dev/cu.usbmodem*"))
    if "XIAO nRF52840" not in usb() or len(ports) != 1:
        sys.exit("serial flashing needs exactly one XIAO board in bootloader mode; double-tap RESET")
    tool = os.path.join(os.path.dirname(sys.executable), "adafruit-nrfutil")
    with tempfile.TemporaryDirectory() as d:
        hexa, pkg = os.path.join(d, "app.hex"), os.path.join(d, "app.zip")
        open(hexa, "w").write(ihex(img))
        subprocess.run([tool, "dfu", "genpkg", "--dev-type", "0x0052", "--application", hexa, pkg], check=True, capture_output=True)
        out = subprocess.run([tool, "dfu", "serial", "-pkg", pkg, "-p", ports[0], "-b", "115200", "--singlebank"],
                             capture_output=True, text=True, timeout=240).stdout
    if "Device programmed" not in out:
        sys.exit("serial flashing failed:\n" + out[-800:])
    print("sent through the serial port")


if not os.path.exists(disk + "/INFO_UF2.TXT"):
    # the disk not appearing is not fatal: the serial port is the other way in
    if subprocess.run([sys.executable, os.path.join(here, "to_bootloader.py")], capture_output=True).returncode:
        serial_only = True
if serial_only:
    time.sleep(3)
    serial_flash()
else:
    time.sleep(0.5)
    subprocess.run(["cp", "-X", img, disk + "/"], capture_output=True)  # I/O error at reboot is expected
for _ in range(80):
    if '"USB Product Name" = "%s"' % name in usb():
        time.sleep(1.5); print("flashed:", name); sys.exit(0)
    time.sleep(0.25)
sys.exit("board did not come back as " + name)

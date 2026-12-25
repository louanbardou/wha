#!/usr/bin/env python3
"""Encryption at rest for Wha: one LUKS2 volume per account (run as root).

  plan                      what would be migrated, sizes only (changes nothing)
  migrate NAME [--apply]    NAME = owner | sync | u<id>x<space> ; dry run without --apply.
                            The recovery passphrase is read on stdin (kept on the Mac, never stored here).
  rollback NAME             back to a plain folder, with everything written since
  finalize NAME             delete the plain copy kept by migrate (only after a reboot went well)
  open-all                  boot: open and mount every volume (keys unsealed by the TPM)
  recover NAME              TPM lost or changed: open with the recovery passphrase (stdin) and seal a new key
  erase NAME                destroy the keys, then the volume (crypto erase)
  install                   copy this script, add the boot unit, and the hooks in the account provisioner
"""
import hashlib, json, os, re, secrets, shutil, stat, subprocess, sys, time
from pathlib import Path

CONF = Path(os.environ.get("WHA_CRYPT_CONF", "/etc/wha-crypt"))         # sealed keys + registry, root only
IMAGES = Path(os.environ.get("WHA_CRYPT_IMAGES", "/var/lib/wha-crypt"))  # the encrypted images, root only
UNITS = os.environ.get("WHA_CRYPT_UNITS", "bracelet*,wha*,wha-*,wha@*")  # "" = touch no service (tests)
PREFIX = os.environ.get("WHA_CRYPT_PREFIX", "wha-")                      # device mapper names
SEAL = os.environ.get("WHA_CRYPT_SEAL", "host+tpm2")
TARGETS = {"owner": ("/var/lib/bracelet", "40G"), "sync": ("/opt/wha/sync/data", "30G")}
BOOT = "wha-crypt-open.service"


def run(*cmd, data=None, check=True):
    p = subprocess.run(cmd, input=data, capture_output=True)
    if check and p.returncode:
        raise RuntimeError(f"{cmd[0]} {cmd[1] if len(cmd) > 1 else ''}: {p.stderr.decode(errors='replace').strip()[:300]}")
    return p.stdout


def target(name):
    reg = CONF / f"{name}.json"
    if reg.is_file():
        return json.loads(reg.read_text())
    if name in TARGETS:
        d, size = TARGETS[name]
    elif os.environ.get("WHA_CRYPT_TEST_DIR"):
        d, size = f"{os.environ['WHA_CRYPT_TEST_DIR']}/{name}", "64M"
    else:
        if not re.fullmatch(r"u[0-9]{1,9}x[0-9a-f]{12}", name):
            raise SystemExit("unknown name")
        d, size = f"/var/lib/wha/users/{name}", "8G"
    return {"dir": d, "size": size, "image": str(IMAGES / f"{name}.img")}


def mapper(name):
    return f"/dev/mapper/{PREFIX}{name}"


def mounted(path):
    return os.path.ismount(path)


def seal(name, key):
    out = CONF / f"{name}.cred"
    run("systemd-creds", "encrypt", f"--with-key={SEAL}", f"--name=wha-{name}", "-", str(out), data=key)
    os.chmod(out, 0o600)


def unseal(name):
    return run("systemd-creds", "decrypt", f"--name=wha-{name}", str(CONF / f"{name}.cred"), "-")


def open_luks(name, t, secret):
    if not os.path.exists(mapper(name)):
        run("cryptsetup", "open", "--type", "luks2", "--key-file=-", t["image"], PREFIX + name, data=secret)


def mount(name, where):
    Path(where).mkdir(parents=True, exist_ok=True)
    # account folders never follow links (as var-lib-wha-users.mount does); the owner and sync folders behave as before
    links = ",nosymfollow" if re.fullmatch(r"u[0-9]+x[0-9a-f]{12}", name) else ""
    run("mount", "-o", "nosuid,nodev,noatime" + links, mapper(name), str(where))


def close(name, t):
    if mounted(t["dir"]):
        run("umount", t["dir"])
    if os.path.exists(mapper(name)):
        run("cryptsetup", "close", PREFIX + name)


def create(name, t, recovery):
    for p in (CONF, IMAGES):
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(p, 0o700)
    if os.path.exists(t["image"]):
        raise SystemExit("an image already exists for this name: nothing is overwritten")
    key = secrets.token_bytes(64)
    run("truncate", "-s", t["size"], t["image"])
    os.chmod(t["image"], 0o600)
    try:
        # slot 0: random machine key (no need for a slow derivation) ; slot 1: recovery passphrase (slow)
        run("cryptsetup", "luksFormat", "--type", "luks2", "--batch-mode", "--pbkdf", "pbkdf2",
            "--pbkdf-force-iterations", "1000", "--key-file=-", t["image"], data=key)
        keyfile = Path("/dev/shm") / f".wha-{secrets.token_hex(8)}"
        fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.write(fd, key)
        os.close(fd)
        try:
            run("cryptsetup", "luksAddKey", "--batch-mode", f"--key-file={keyfile}", t["image"], "-", data=recovery)
        finally:
            keyfile.unlink()
        seal(name, key)
        if unseal(name) != key:
            raise RuntimeError("the sealed key does not read back")
        open_luks(name, t, key)
        run("mkfs.ext4", "-q", "-m", "0", mapper(name))
    except BaseException:
        run("cryptsetup", "close", PREFIX + name, check=False)
        for p in (t["image"], CONF / f"{name}.cred"):
            Path(p).unlink(missing_ok=True)
        raise


def manifest(top):
    """Every entry under top: type, mode, owner, content hash. Nothing is printed."""
    out = {}
    for root, dirs, files in os.walk(top):
        for n in dirs + files:
            p = os.path.join(root, n)
            s = os.lstat(p)
            rel = os.path.relpath(p, top)
            if rel == "lost+found":
                continue
            if stat.S_ISREG(s.st_mode):
                h = hashlib.sha256()
                with open(p, "rb") as f:
                    for block in iter(lambda: f.read(1 << 20), b""):
                        h.update(block)
                what = h.hexdigest()
            else:
                what = os.readlink(p) if stat.S_ISLNK(s.st_mode) else "-"
            out[rel] = (stat.S_IFMT(s.st_mode), stat.S_IMODE(s.st_mode), s.st_uid, s.st_gid, what)
    return out


def active_units():
    if not UNITS:
        return []
    rows = run("systemctl", "list-units", "--no-legend", "--plain", "--state=active,activating,reloading",
               "--type=service,timer,path", *UNITS.split(",")).decode().split("\n")
    return [r.split()[0] for r in rows if r.strip() and not r.startswith(BOOT)]


class Stopped:
    """Every Wha service stopped for the time of a copy, started again whatever happens."""
    def __enter__(self):
        self.units = active_units()
        triggers = [u for u in self.units if not u.endswith(".service")]
        for group in (triggers, [u for u in self.units if u.endswith(".service")]):
            if group:
                run("systemctl", "stop", *group)
        return self

    def __exit__(self, *a):
        if self.units:
            run("systemctl", "start", "--no-block", *self.units, check=False)


def in_use(path):
    return bool(shutil.which("lsof")) and bool(run("lsof", "-t", "+D", str(path), check=False).strip())


def copy_checked(src, dst):
    run("cp", "-a", "--sparse=auto", f"{src}/.", f"{dst}/")
    st = os.stat(src)
    os.chown(dst, st.st_uid, st.st_gid)
    os.chmod(dst, stat.S_IMODE(st.st_mode))
    if manifest(src) != manifest(dst):
        raise RuntimeError("the copy differs from the original")


def size_of(path):
    return sum(os.lstat(os.path.join(r, f)).st_blocks * 512 for r, _, fs in os.walk(path) for f in fs)


def migrate(name, apply, recovery):
    t = target(name)
    d = Path(t["dir"])
    if not d.is_dir() or mounted(d):
        raise SystemExit("nothing to migrate (missing, or already a volume)")
    used, limit = size_of(d), int(t["size"][:-1]) << {"M": 20, "G": 30}[t["size"][-1]]
    free = shutil.disk_usage(d).free
    print(f"{name}: {d} {used / 1e9:.2f} GB, volume {t['size']}, free on disk {free / 1e9:.0f} GB")
    if used * 1.5 > limit or used * 2.5 > free:
        raise SystemExit("not enough room")
    if not apply:
        print("dry run: would stop", len(active_units()), "services/timers, copy, compare every file, keep the plain copy, mount")
        return
    if len(recovery) < 32:
        raise SystemExit("recovery passphrase (32+ characters) expected on stdin")
    plain = Path(f"{d}.plain-{time.strftime('%Y%m%d-%H%M%S')}")
    stage = IMAGES / f"stage-{name}"
    st = os.stat(d)
    with Stopped():
        if in_use(d):
            raise SystemExit("a process still has files open there: nothing done")
        create(name, t, recovery)
        try:
            mount(name, stage)
            copy_checked(d, stage)
            run("umount", str(stage))
            stage.rmdir()
            os.rename(d, plain)
            try:
                d.mkdir(mode=0o700)
                os.chown(d, st.st_uid, st.st_gid)
                run("chattr", "+i", str(d))  # if the volume ever fails to open, no service can write in clear here
                mount(name, d)
            except BaseException:
                run("chattr", "-i", str(d), check=False)
                if d.is_dir() and not mounted(d):
                    d.rmdir()
                os.rename(plain, d)
                raise
        except BaseException:
            if mounted(stage):
                run("umount", str(stage))
            run("cryptsetup", "close", PREFIX + name, check=False)
            Path(t["image"]).unlink(missing_ok=True)
            (CONF / f"{name}.cred").unlink(missing_ok=True)
            raise
        (CONF / f"{name}.json").write_text(json.dumps({**t, "plain": str(plain)}))
    print(f"{name}: now encrypted. Plain copy kept in {plain} until: finalize {name}")


def rollback(name):
    t = target(name)
    d = Path(t["dir"])
    if not (CONF / f"{name}.json").is_file() or not mounted(d):
        raise SystemExit("not an open volume")
    back = Path(f"{d}.back-{time.strftime('%Y%m%d-%H%M%S')}")
    with Stopped():
        if in_use(d):
            raise SystemExit("a process still has files open there: nothing done")
        back.mkdir(mode=0o700)
        copy_checked(d, back)
        shutil.rmtree(back / "lost+found", ignore_errors=True)
        run("umount", str(d))
        run("chattr", "-i", str(d))
        d.rmdir()
        os.rename(back, d)
        run("cryptsetup", "close", PREFIX + name)
        # the image and its key stay, renamed, so that even the rollback can be undone
        os.rename(t["image"], t["image"] + ".rolled-back")
        os.rename(CONF / f"{name}.json", CONF / f"{name}.json.rolled-back")
    print(f"{name}: plain folder again")


def finalize(name):
    t = target(name)
    if not mounted(t["dir"]) or not t.get("plain"):
        raise SystemExit("not an open migrated volume")
    if os.path.isdir(t["plain"]):
        shutil.rmtree(t["plain"])
    print(f"{name}: plain copy removed")


def erase(name):
    t = target(name)
    d = Path(t["dir"])
    close(name, t)
    if os.path.exists(t["image"]):
        run("cryptsetup", "luksErase", "--batch-mode", t["image"])  # every key slot gone: unreadable for good
        os.unlink(t["image"])
    for p in (CONF / f"{name}.cred", CONF / f"{name}.json"):
        p.unlink(missing_ok=True)
    if t.get("plain"):
        shutil.rmtree(t["plain"], ignore_errors=True)
    if d.is_dir():
        run("chattr", "-i", str(d), check=False)
    print(f"{name}: erased")


def open_all():
    failed = []
    for reg in sorted(CONF.glob("*.json")):
        name, t = reg.stem, json.loads(reg.read_text())
        try:
            if not mounted(t["dir"]):
                open_luks(name, t, unseal(name))
                mount(name, t["dir"])
            print("open", name, flush=True)
        except Exception as e:
            failed.append(name)
            print("NOT open", name, str(e)[:200], flush=True)
    if failed:
        raise SystemExit(1)


def recover(name, recovery):
    t = target(name)
    open_luks(name, t, recovery)
    new = secrets.token_bytes(64)
    keyfile = Path("/dev/shm") / f".wha-{secrets.token_hex(8)}"
    fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, new)
    os.close(fd)
    try:
        run("cryptsetup", "luksKillSlot", "--batch-mode", "--key-file=-", t["image"], "0", data=recovery, check=False)
        run("cryptsetup", "luksAddKey", "--batch-mode", "--key-slot", "0", "--pbkdf", "pbkdf2", "--pbkdf-force-iterations",
            "1000", "--key-file=-", t["image"], str(keyfile), data=recovery)
    finally:
        keyfile.unlink()
    seal(name, new)
    if not mounted(t["dir"]):
        mount(name, t["dir"])
    print(f"{name}: open, new sealed key")


PROVISION_HOOK = ('def erase(name):\n    if os.path.exists(f"/etc/wha-crypt/{name}.json"):  # wha-crypt\n'
                  '        systemctl("disable", "--now", "--quiet", *(u.format(name) for u in UNITS))\n'
                  '        subprocess.run(["/usr/local/lib/wha/wha_crypt.py", "erase", name], check=True, timeout=300)\n'
                  '        (SPACES / name).rmdir()\n')


def patch_provision(text):
    """Account erasure = crypto erase. A new account keeps being created as before: encrypt it with `migrate`."""
    if "# wha-crypt" in text:
        return text
    if text.count("def erase(name):\n") != 1:
        raise SystemExit("provision.py changed: hook not added")
    return text.replace("def erase(name):\n", PROVISION_HOOK)


def install():
    lib = Path("/usr/local/lib/wha")
    prov = lib / "provision.py"
    new = patch_provision(prov.read_text())
    compile(new, "provision.py", "exec")
    shutil.copy2(__file__, lib / "wha_crypt.py")
    os.chmod(lib / "wha_crypt.py", 0o700)
    if new != prov.read_text():
        shutil.copy2(prov, f"{prov}.bak-crypt")
        prov.write_text(new)
    Path(f"/etc/systemd/system/{BOOT}").write_text(
        "[Unit]\nDescription=Wha encrypted volumes\nAfter=var-lib-wha-users.mount\nRequires=var-lib-wha-users.mount\n\n"
        "[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/local/lib/wha/wha_crypt.py open-all\n\n"
        "[Install]\nWantedBy=multi-user.target\n")
    units = run("systemctl", "list-unit-files", "--no-legend", "--type=service", "bracelet*", "wha*", "wha-*").decode()
    for row in units.split("\n"):
        unit = row.split()[0] if row.strip() else ""
        if unit and unit != BOOT:
            drop = Path(f"/etc/systemd/system/{unit}.d")
            drop.mkdir(exist_ok=True)
            (drop / "wha-crypt.conf").write_text(f"[Unit]\nWants={BOOT}\nAfter={BOOT}\n")
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", "--now", BOOT)
    print("installed")


def plan():
    names = ["owner", "sync"] + sorted(p.name for p in Path("/var/lib/wha/users").iterdir() if p.is_dir() and "." not in p.name)
    for name in names:
        try:
            migrate(name, False, b"")
        except SystemExit as e:
            print(name, e)


def main():
    if os.geteuid():
        raise SystemExit("run as root")
    os.umask(0o077)
    cmd, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 else ("", [])
    secret = lambda: sys.stdin.buffer.readline().rstrip(b"\n")
    if cmd == "plan":
        plan()
    elif cmd == "migrate" and args:
        migrate(args[0], "--apply" in args, secret() if "--apply" in args else b"")
    elif cmd == "rollback" and args:
        rollback(args[0])
    elif cmd == "finalize" and args:
        finalize(args[0])
    elif cmd == "open-all":
        open_all()
    elif cmd == "recover" and args:
        recover(args[0], secret())
    elif cmd == "erase" and args:
        erase(args[0])
    elif cmd == "install":
        install()
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()

import errno
import hashlib
import os
import re
if os.name == "nt":
    import msvcrt
else:
    import fcntl
from pathlib import Path
from uuid import UUID


def canonical_device(device):
    """IDs exported by discovery also name locks shared with the desktop and CLI."""
    raw = str(device)
    if raw.startswith("android:"):
        serial = raw.removeprefix("android:")
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:\[\]%-]{0,180}", serial):
            return raw
        raise ValueError("Invalid Android serial")
    if raw.startswith("iphone:"):
        hardware = raw.removeprefix("iphone:")
        if re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{16}|[0-9a-fA-F]{40}", hardware):
            return "iphone:" + hardware.upper()
        raise ValueError("Invalid physical iOS hardware UDID")
    return str(UUID(raw)).upper()


def device_kind(device):
    provider, separator, _ = canonical_device(device).partition(":")
    return provider if separator else "simulator"


def target_id(device):
    return canonical_device(device).split(":", 1)[-1]


class Leases:
    """One stdio connection owns a set of per-device kernel locks."""

    def __init__(self, directory: Path):
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.directory = directory
        self.files = {}

    def claim(self, device):
        udid = canonical_device(device)
        if udid not in self.files:
            # Windows reserves ':' in paths. All clients on that host use the same digest.
            filename = hashlib.sha256(udid.encode()).hexdigest() if os.name == "nt" else udid
            lock = (self.directory / filename).open("a+b")
            try:
                if os.name == "nt":
                    lock.seek(0)
                    msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                lock.close()
                if exc.errno not in (errno.EACCES, errno.EAGAIN, errno.EDEADLK):
                    raise
                raise ValueError(f"{udid} is held by another session") from None
            self.files[udid] = lock
        return udid

    def require(self, device):
        udid = canonical_device(device)
        if udid not in self.files:
            raise ValueError(f"Claim {udid} in this session first")
        return udid

    def release(self, device):
        self.files.pop(self.require(device)).close()

    def close(self):
        for lock in self.files.values():
            lock.close()
        self.files.clear()

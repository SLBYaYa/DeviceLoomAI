import errno
import hashlib
import os
import re
if os.name == "nt":
    import msvcrt
else:
    import fcntl
from pathlib import Path
from uuid import UUID, uuid4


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


def device_busy(device, directory=None):
    """Read the actual lock, never infer ownership from a leftover lock file."""
    if os.name == "nt":
        return False
    root = directory or (Path.home() / "Library/Application Support/SimGrid/leases")
    try:
        fd = os.open(root / canonical_device(device), os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except (OSError, ValueError):
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


class Leases:
    """One stdio connection owns a set of per-device kernel locks."""

    def __init__(self, directory: Path, *, announce_ai=False, announce_tool=False):
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.directory = directory
        self.files = {}
        self.announce_ai = announce_ai and os.name != "nt"
        self.announce_tool = announce_tool and os.name != "nt"
        self.controllers = directory / ".controllers"
        self.identities = {}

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
            if self.announce_ai or self.announce_tool:
                # Announce only after acquiring the real lock. Each claim has its
                # own generation so an old stop request cannot hit a later job.
                identity = uuid4().hex
                try:
                    self.controllers.mkdir(mode=0o700, exist_ok=True)
                    tmp = self.controllers / identity
                    tmp.write_text(f"{os.getpid()}:{identity}" + (":tool" if self.announce_tool else ""), encoding="ascii")
                    tmp.replace(self.controllers / udid)
                    self.identities[udid] = identity
                except OSError:
                    self.files.pop(udid).close()
                    raise
        return udid

    def require(self, device):
        udid = canonical_device(device)
        if udid not in self.files:
            raise ValueError(f"Claim {udid} in this session first")
        return udid

    def release(self, device):
        key = self.require(device)
        identity = self.identities.pop(key, None)
        try:
            if identity:
                (self.controllers / key).unlink(missing_ok=True)
                (self.controllers / ("stop-" + identity)).unlink(missing_ok=True)
        except OSError:
            # Metadata is advisory. A cleanup error must never retain a lock.
            pass
        finally:
            self.files.pop(key).close()

    def pending_interrupts(self):
        return [(key, identity) for key, identity in self.identities.items()
                if (self.controllers / ("stop-" + identity)).is_file()]

    def close(self):
        for key in list(self.files):
            self.release(key)

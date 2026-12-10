"""Global SimGrid appearance shared with the native application."""
import os
from tempfile import NamedTemporaryFile

MODES = {"system", "light", "dark"}


def load(directory):
    try:
        mode = (directory / "appearance").read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return "system"
    return mode if mode in MODES else "system"


def save(directory, mode):
    if not isinstance(mode, str) or mode not in MODES:
        raise ValueError("选择跟随系统、浅色或深色")
    directory.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(mode="w", dir=directory, prefix=".appearance-", delete=False) as tmp:
        try:
            tmp.write(mode + "\n")
            tmp.close()
            os.replace(tmp.name, directory / "appearance")
        finally:
            if os.path.exists(tmp.name):
                os.unlink(tmp.name)
    return mode

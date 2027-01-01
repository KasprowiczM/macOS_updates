"""One run at a time: lock with PID, creation time, and stale-PID release.

The lock lives at <state>/lock (mu_paths.data_paths; MAC_UPDATE_LOCK_FILE
wins), shared by every copy of the toolkit for this user. ``repo_root`` is kept
for the call signature and as the fallback when the state folder cannot be
resolved. A live holder of the old per-checkout lock (<checkout>/.mac-update.lock)
is still respected and never removed.
"""

from __future__ import annotations

import errno
import os
import time
from pathlib import Path


class LockError(RuntimeError):
    pass


def lock_path(repo_root: Path) -> Path:
    override = os.environ.get("MAC_UPDATE_LOCK_FILE")
    if override:
        return Path(override)
    try:
        import mu_paths
        return Path(mu_paths.data_paths()["lock"])
    except Exception:
        return legacy_lock_path(repo_root)


def legacy_lock_path(repo_root: Path) -> Path:
    return Path(repo_root) / ".mac-update.lock"


def live_holder(repo_root: Path):
    """PID of a live run holding the new or the old lock, else None."""
    for path in (lock_path(repo_root), legacy_lock_path(repo_root)):
        pid = _read(path).get("pid") if path.exists() else None
        payload = _read(path) if path.exists() else {}
        if pid and pid != os.getpid() and holder_alive(payload):
            return pid
    return None


def acquire(repo_root: Path, *, stale_after_seconds: int = 3600) -> Path:
    path = lock_path(repo_root)
    legacy = legacy_lock_path(repo_root)
    if legacy != path and legacy.exists():
        legacy_payload = _read(legacy)
        pid = legacy_payload.get("pid")
        if pid and pid != os.getpid() and holder_alive(legacy_payload):
            raise LockError(f"Lock held by pid {pid} (old lock {legacy})")
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    except OSError:
        pass
    flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY
    with _Guard(path):
        try:
            fd = os.open(str(path), flags, 0o600)
        except FileExistsError:
            payload = _read(path)
            pid = payload.get("pid")
            if pid == os.getpid():
                return path
            started = payload.get("started_unix", 0.0)
            if pid and holder_alive(payload):
                raise LockError(f"Lock held by pid {pid} since {payload.get('started')}")
            if pid:
                path.unlink(missing_ok=True)
            elif time.time() - float(started or 0) > stale_after_seconds:
                path.unlink(missing_ok=True)
            else:
                raise LockError(f"Lock file exists at {path}")
            try:
                fd = os.open(str(path), flags, 0o600)
            except FileExistsError as exc:
                raise LockError(f"Lock file exists at {path}") from exc
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(
                f"pid={os.getpid()}\n"
                f"started={time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}\n"
                f"started_unix={time.time()}\n"
                f"lstart={proc_start(os.getpid())}\n"
            )
    try:
        path.chmod(0o600)
    except OSError:
        pass
    return path


def release(repo_root: Path) -> None:
    path = lock_path(repo_root)
    if not path.exists():
        return
    payload = _read(path)
    pid = payload.get("pid")
    if pid in (None, os.getpid()):
        path.unlink(missing_ok=True)


def proc_start(pid: int) -> str:
    """Process start time as ps prints it (empty when unknown)."""
    import subprocess
    try:
        out = subprocess.run(
            ["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True,
            text=True, timeout=5, env={**os.environ, "LC_ALL": "C", "TZ": "UTC"},
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
    return " ".join(out.split())


def holder_alive(payload: dict) -> bool:
    """PID exists and, when a start time was recorded, it is the same process."""
    pid = payload.get("pid")
    if not pid or not _pid_alive(pid):
        return False
    rec = payload.get("lstart")
    if rec:
        cur = proc_start(pid)
        if cur and cur != rec:
            return False
    return True


class _Guard:
    """Short mkdir mutex (shared with lib/run_lock.sh) around check-then-take."""

    def __init__(self, path: Path):
        self.dir = str(path) + ".guard"

    def __enter__(self):
        tries = 0
        while True:
            try:
                os.mkdir(self.dir)
                return self
            except FileExistsError:
                tries += 1
                if tries >= 50:
                    try:
                        os.rmdir(self.dir)
                    except OSError:
                        pass
                    tries = 0
                time.sleep(0.1)
            except OSError:
                return self  # unwritable state dir: fall back to O_EXCL alone

    def __exit__(self, *exc):
        try:
            os.rmdir(self.dir)
        except OSError:
            pass


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError as exc:
        if getattr(exc, "errno", None) == errno.ESRCH:
            return False
        if getattr(exc, "errno", None) == errno.EPERM:
            return True
        return False


def _read(path: Path) -> dict:
    data: dict = {}
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            if "=" not in line:
                continue
            key, value = line.split("=", 1)
            if key == "pid":
                try:
                    data["pid"] = int(value)
                except ValueError:
                    data["pid"] = None
            elif key == "started_unix":
                try:
                    data["started_unix"] = float(value)
                except ValueError:
                    data["started_unix"] = 0.0
            else:
                data[key] = value
    except OSError:
        return {}
    return data

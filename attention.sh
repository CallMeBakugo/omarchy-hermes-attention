#!/usr/bin/env bash
# Install a single, commit-pinned hook and keep stdin available for Hermes.
exec /usr/bin/python3 -I /dev/fd/3 "$@" 3<<'HERMES_HOOK'
"""Read and update the local Hermes approval state."""
import fcntl
import hashlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import time
from contextlib import contextmanager

INPUT_LIMIT = 64 * 1024
STATE_LIMIT = 16 * 1024
FIELD_LIMITS = {"command": 500, "description": 240, "patternKeys": 256,
                "sessionKey": 128, "surface": 64}
DIRECTORY = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW
SAFE_FILE = os.O_NOFOLLOW | os.O_NONBLOCK
STATE_NAME = "state.json"
MAX_AGE = 240 * 60  # Upper limit of staleMin in manifest.json


def require_private_directory(fd):
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("Private directory required")


@contextmanager
def state_directory(create):
    base = os.environ.get("XDG_RUNTIME_DIR", "")
    if not os.path.isabs(base):
        raise ValueError("Absolute XDG_RUNTIME_DIR required")
    parts = os.path.normpath(base).split("/")
    fd = os.open("/", DIRECTORY)
    try:
        for part in filter(None, parts):
            child = os.open(part, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        require_private_directory(fd)
        if create:
            try:
                os.mkdir("hermes-attention", 0o700, dir_fd=fd)
            except FileExistsError:
                pass
        child = os.open("hermes-attention", DIRECTORY, dir_fd=fd)
        os.close(fd)
        fd = child
        require_private_directory(fd)
        yield fd
    finally:
        os.close(fd)


def private_file(fd):
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
            or info.st_nlink != 1 or info.st_mode & 0o077):
        raise PermissionError("Private regular file required")
    return info


def clipped(value, limit):
    if isinstance(value, list):
        value = ",".join(item for item in value if isinstance(item, str))
    if not isinstance(value, str):
        return ""
    return value if len(value) <= limit else value[:limit - 1] + "…"


def number(value):
    return value if type(value) is int and 0 <= value <= 0xffffffff else 0


def read_state(directory):
    try:
        fd = os.open(STATE_NAME, os.O_RDONLY | SAFE_FILE, dir_fd=directory)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as source:
        info = private_file(source.fileno())
        if info.st_size > STATE_LIMIT:
            raise ValueError("State too large")
        raw = source.read(STATE_LIMIT + 1)
        if len(raw) > STATE_LIMIT:
            raise ValueError("State too large")
    state = json.loads(raw)
    if not isinstance(state, dict):
        raise ValueError("Invalid state")
    if state.get("pending") is not True:
        return {"pending": False}
    result = {key: clipped(state[key], limit) for key, limit in FIELD_LIMITS.items() if key in state}
    # Older hooks did not assign generations. Include file identity and mtime
    # so their same-second requests can also expire conditionally.
    generation = state.get("generation")
    if not isinstance(generation, str) or not re.fullmatch("[0-9a-f]{32}", generation):
        generation = hashlib.blake2s(raw + str((info.st_ino, info.st_mtime_ns)).encode(),
                                     digest_size=16).hexdigest()
    return dict(result, pending=True, count=max(1, number(state.get("count"))),
                since=number(state.get("since")), notifId=number(state.get("notifId")),
                generation=generation)


def write_state(directory, state):
    tmp = ".pending-" + secrets.token_hex(12)
    fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY | SAFE_FILE, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as out:
            data = json.dumps(state, ensure_ascii=True, separators=(",", ":")).encode()
            if len(data) > STATE_LIMIT:
                raise ValueError("State too large")
            out.write(data)
        os.replace(tmp, STATE_NAME, src_dir_fd=directory, dst_dir_fd=directory)
    finally:
        try:
            os.unlink(tmp, dir_fd=directory)
        except FileNotFoundError:
            pass


def notify(previous_id):
    replace = ["-r", str(previous_id)] if previous_id else []
    try:
        reply = subprocess.run(["notify-send", "-u", "critical", "-i", "dialog-warning",
                                *replace, "-p", "--", "Hermes needs your approval",
                                "An agent is waiting - open the attention panel for the command"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
        return number(int(reply.stdout)) if reply.returncode == 0 else 0
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return 0


def clear(directory, previous):
    if previous.get("notifId"):
        try:
            subprocess.run(["busctl", "--user", "call", "org.freedesktop.Notifications",
                            "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
                            "CloseNotification", "u", str(previous["notifId"])],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            pass
    write_state(directory, {"pending": False})


def expired(state):
    if not state or not state.get("pending"):
        return False
    age = int(time.time()) - state["since"]
    return age < 0 or age >= MAX_AGE


def publish(directory):
    try:
        state = read_state(directory)
        if expired(state):
            state = {"pending": False}
    except (OSError, ValueError, RecursionError):
        state = None
    print(json.dumps(state, separators=(",", ":")), flush=True)


def watch_state():
    from gi.repository import Gio, GLib

    with state_directory(True) as directory:
        # Watch the directory inode. Atomic replacements keep this watch alive
        # and no unvalidated file content crosses into the desktop shell.
        folder = Gio.File.new_for_path(f"/proc/self/fd/{directory}")
        monitor = folder.monitor_directory(Gio.FileMonitorFlags.WATCH_MOVES, None)
        loop = GLib.MainLoop()
        pending = 0

        def emit():
            nonlocal pending
            pending = 0
            publish(directory)
            return False

        def changed(_, file, other, event):
            nonlocal pending
            if file.equal(folder) and event in (Gio.FileMonitorEvent.DELETED, Gio.FileMonitorEvent.MOVED_OUT):
                loop.quit()
            elif not pending and any(item and item.get_basename() == STATE_NAME for item in (file, other)):
                pending = GLib.timeout_add(40, emit)

        def refresh(fd, condition):
            if condition & (GLib.IO_HUP | GLib.IO_ERR) or not os.read(fd, 1024):
                loop.quit()
                return False
            publish(directory)
            return True

        monitor.connect("changed", changed)
        GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, refresh)
        publish(directory)
        try:
            loop.run()
        finally:
            monitor.cancel()


def main(args):
    if args == ["--watch"]:
        watch_state()
        return
    if args == ["--read"]:
        try:
            with state_directory(False) as directory:
                publish(directory)
        except OSError:
            print("null")
        return

    if not args:
        raw = sys.stdin.buffer.read(INPUT_LIMIT + 1)
        if not raw or len(raw) > INPUT_LIMIT:
            return
        payload = json.loads(raw)
        if not isinstance(payload, dict):
            return
        event = payload.get("hook_event_name")
        if event not in ("pre_approval_request", "post_approval_response"):
            return
        extra = payload.get("extra")
        fields = payload | extra if isinstance(extra, dict) else payload
        if fields.get("surface") == "smart":
            return
    elif args == ["--clear"] or (len(args) == 2 and args[0] == "--clear-if"):
        event = "clear"
    else:
        raise ValueError("Unknown command")

    with state_directory(True) as directory:
        lock = os.open("hook.lock", os.O_CREAT | os.O_RDWR | SAFE_FILE, 0o600, dir_fd=directory)
        try:
            private_file(lock)
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                previous = read_state(directory) or {}
            except (ValueError, RecursionError):
                # A new prompt can replace an oversized or malformed legacy
                # record after the file has passed the ownership/type checks.
                if event != "pre_approval_request" and args != ["--clear"]:
                    return
                previous = {}
            if expired(previous):
                # Keep the notification ID for replacement or dismissal.
                previous["count"] = 0
            if event == "pre_approval_request":
                keys = {"patternKeys": "pattern_keys", "sessionKey": "session_key"}
                state = {k: clipped(fields.get(keys.get(k, k)), n) for k, n in FIELD_LIMITS.items()}
                state.update(pending=True, count=min(0xffffffff, previous.get("count", 0) + 1),
                             since=int(time.time()), generation=secrets.token_hex(16),
                             notifId=notify(previous.get("notifId", 0)))
                write_state(directory, state)
            elif previous.get("pending"):
                if event == "post_approval_response" and previous["count"] > 1:
                    # We cannot tell which request remains outstanding.
                    for key in FIELD_LIMITS:
                        previous.pop(key, None)
                    previous["count"] -= 1
                    write_state(directory, previous)
                elif args[:1] != ["--clear-if"] or args[1] == previous["generation"]:
                    clear(directory, previous)
        finally:
            os.close(lock)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, RecursionError) as error:
        sys.exit("Hermes attention: " + type(error).__name__)
HERMES_HOOK

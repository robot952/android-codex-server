"""Storage half of the SSH helper. Concatenate after codex-thread-rebuild.py."""

import contextlib
import errno
import fcntl
import hashlib
import json
import os
import re
import stat
import sys


_REPAIR_LIMIT = 64 * 1024 * 1024
_REPAIR_BACKUPS = ".codex-remote-repairs"
_REPAIR_UUID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"


class _RepairStop(Exception):
    pass


def _repair_check(condition, code="unsafe"):
    if not condition:
        raise _RepairStop(code)


def _repair_open(stack, parent, name, flags=os.O_RDONLY, *, private=False):
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=parent)
    stack.callback(os.close, fd)
    info = os.fstat(fd)
    _repair_check(info.st_uid == os.geteuid())
    _repair_check(not info.st_mode & (0o077 if private else 0o022))
    if flags & os.O_DIRECTORY:
        _repair_check(stat.S_ISDIR(info.st_mode))
    else:
        _repair_check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1)
    return fd


def _repair_verify_name(parent, name, fd):
    named = os.stat(name, dir_fd=parent, follow_symlinks=False)
    _repair_check(os.path.samestat(named, os.fstat(fd)), "conflict")


def _repair_version(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _repair_unchanged(parent, name, version):
    current = os.stat(name, dir_fd=parent, follow_symlinks=False)
    _repair_check(_repair_version(current) == version, "conflict")


def _repair_unique(home, thread_id):
    def fail(error):
        raise error

    match = None
    suffix = "-" + thread_id + ".jsonl"
    for directory, _, names, _ in os.fwalk("sessions", dir_fd=home, onerror=fail):
        for name in names:
            if name.startswith("rollout-") and name.endswith(suffix):
                _repair_check(match is None, "ambiguous")
                match = os.path.join(directory, name)
    _repair_check(match, "not_found")
    _repair_check(re.fullmatch(
        r"sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}/rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}"
        r"T[0-9]{2}-[0-9]{2}-[0-9]{2}-" + thread_id + r"\.jsonl", match))
    return match


def _repair_lock(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise _RepairStop("busy")


@contextlib.contextmanager
def _repair_writer(home, thread_id):
    # Codex 0.171.0 creates and removes the per-thread flock under this
    # coordination lock. Never create a parallel lock layout for older clients.
    with contextlib.ExitStack() as stack:
        try:
            locks = _repair_open(stack, home, "thread-writer-locks", os.O_DIRECTORY)
            guard = _repair_open(stack, locks, ".coordination.lock", os.O_RDWR)
        except FileNotFoundError:
            raise _RepairStop("unsupported")

        def coordinate():
            _repair_lock(guard)
            _repair_verify_name(home, "thread-writer-locks", locks)
            _repair_verify_name(locks, ".coordination.lock", guard)

        coordinate()
        name = thread_id + ".lock"
        try:
            writer = _repair_open(stack, locks, name, os.O_RDWR | os.O_CREAT | os.O_EXCL)
            created = True
        except FileExistsError:
            writer = _repair_open(stack, locks, name, os.O_RDWR)
            created = False
        _repair_lock(writer)
        # Keep the thread exclusively locked but let unrelated native writers
        # open/close their own sessions during the expensive part of repair.
        fcntl.flock(guard, fcntl.LOCK_UN)

        def before_commit():
            coordinate()
            _repair_verify_name(locks, name, writer)

        try:
            yield before_commit
        finally:
            if created:
                try:
                    before_commit()
                    os.unlink(name, dir_fd=locks)
                except (OSError, _RepairStop):
                    # A stale unlocked inode can be reused by Codex. Never
                    # unlink a different writer's lock or mask the real result.
                    pass


def _repair_validate(data, thread_id):
    _repair_check(isinstance(data, bytes) and data.endswith(b"\n"), "unsupported")
    _repair_check(len(data) <= _REPAIR_LIMIT, "too_large")
    first = json.loads(data[:data.index(b"\n")])
    _repair_check(isinstance(first, dict) and first.get("type") == "session_meta"
                  and isinstance(first.get("payload"), dict)
                  and first["payload"].get("id") == thread_id)


def _repair_read(fd, thread_id):
    initial = os.fstat(fd)
    _repair_check(initial.st_size <= _REPAIR_LIMIT, "too_large")
    with os.fdopen(os.dup(fd), "rb") as src:
        data = src.read(initial.st_size + 1)
    _repair_check(len(data) == initial.st_size and
                  _repair_version(initial) == _repair_version(os.fstat(fd)), "conflict")
    _repair_validate(data, thread_id)
    return data


def _repair_hash(data):
    return hashlib.sha256(data).hexdigest()


def _repair_verify_file(parent, name, digest):
    with contextlib.ExitStack() as stack:
        fd = _repair_open(stack, parent, name, private=True)
        info = os.fstat(fd)
        _repair_check(info.st_size <= _REPAIR_LIMIT, "too_large")
        actual = hashlib.sha256()
        remaining = info.st_size
        while remaining:
            chunk = os.read(fd, min(remaining, 256 * 1024))
            _repair_check(chunk, "conflict")
            actual.update(chunk)
            remaining -= len(chunk)
        _repair_check(actual.hexdigest() == digest and
                      _repair_version(info) == _repair_version(os.fstat(fd)), "conflict")
        _repair_verify_name(parent, name, fd)
        return _repair_version(info)


@contextlib.contextmanager
def _repair_stage(parent, data, digest):
    name = ".repair-" + os.urandom(16).hex()
    with contextlib.ExitStack() as stack:
        fd = _repair_open(stack, parent, name, os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                          private=True)
        try:
            with os.fdopen(os.dup(fd), "wb") as dst:
                dst.write(data)
                dst.flush()
                os.fsync(dst.fileno())
            version = _repair_verify_file(parent, name, digest)
            _repair_verify_name(parent, name, fd)
            yield name, version
        finally:
            try:
                _repair_verify_name(parent, name, fd)
                os.unlink(name, dir_fd=parent)
            except FileNotFoundError:
                pass


def _repair_backup_dir(stack, home, action):
    if action == "repair":
        try:
            os.mkdir(_REPAIR_BACKUPS, mode=0o700, dir_fd=home)
            os.fsync(home)
        except FileExistsError:
            pass
    try:
        return _repair_open(stack, home, _REPAIR_BACKUPS, os.O_DIRECTORY, private=True)
    except FileNotFoundError:
        raise _RepairStop("no_backup")


def _repair_snapshot(backups, thread_id, current, action):
    # The name binds the exact pair of byte streams. Never replace a backup,
    # even on a retry after a crash between backup and rollout installation.
    original_hash = _repair_hash(current)
    previous = [name for name in os.listdir(backups) if name.startswith(thread_id + ".")]
    matches = [name for name in previous if name.startswith(thread_id + "." + original_hash + ".")]
    if matches:
        _repair_check(len(matches) == 1, "conflict")
        name = matches[0]
        _repair_check(re.fullmatch(thread_id + r"\.[0-9a-f]{64}\.[0-9a-f]{64}\.bak", name),
                      "conflict")
        digest = name.split(".")[2]
        with contextlib.ExitStack() as stack:
            fd = _repair_open(stack, backups, name, private=True)
            version = _repair_version(os.fstat(fd))
            restored = _repair_read(fd, thread_id)
            _repair_check(_repair_hash(restored) == digest, "conflict")
            _repair_check(action == "restore", "already_repaired")
            return restored, digest, (name, version)
    if action == "restore":
        raise _RepairStop("conflict" if previous else "no_backup")
    replacement = rebuild(current, thread_id)
    _repair_validate(replacement, thread_id)
    _repair_check(replacement != current, "already_repaired")
    digest = _repair_hash(replacement)
    prefix = thread_id + "." + digest + "."
    name = prefix + original_hash + ".bak"
    _repair_check(all(not other.startswith(prefix) or other == name for other in previous),
                  "conflict")
    if name not in previous:
        with _repair_stage(backups, current, original_hash) as (stage, _):
            os.link(stage, name, src_dir_fd=backups, dst_dir_fd=backups, follow_symlinks=False)
    os.fsync(backups)
    version = _repair_verify_file(backups, name, original_hash)
    return replacement, digest, (name, version)


def _repair_install(directory, name, version, stage, digest, current):
    _repair_unchanged(directory, *stage)
    _repair_unchanged(directory, name, version)
    os.replace(stage[0], name, src_dir_fd=directory, dst_dir_fd=directory)
    installed = _repair_version(os.stat(name, dir_fd=directory, follow_symlinks=False))
    # A rename can change ctime, but not the inode, byte count or mtime.
    _repair_check(installed[:-1] == stage[1][:-1], "conflict")
    try:
        os.fsync(directory)
        _repair_verify_file(directory, name, digest)
    except Exception:
        # Undo a local durability/readback failure only if the new file is
        # still ours. Never overwrite intervening changes to save a rollback.
        original_hash = _repair_hash(current)
        with _repair_stage(directory, current, original_hash) as rollback:
            _repair_unchanged(directory, *rollback)
            _repair_unchanged(directory, name, installed)
            os.replace(rollback[0], name, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
            _repair_verify_file(directory, name, original_hash)
        raise


def _repair_run(args):
    _repair_check(sys.platform.startswith("linux"), "unsupported")
    _repair_check(len(args) in (2, 3))
    thread_id, action = args[:2]
    _repair_check(re.fullmatch(_REPAIR_UUID, thread_id) and action in ("repair", "restore"))
    root = os.environ.get("CODEX_HOME") or os.path.join(os.environ.get("HOME", ""), ".codex")
    root = root.rstrip("/")
    _repair_check(os.path.isabs(root) and os.path.realpath(root) == root)
    with contextlib.ExitStack() as stack:
        home = _repair_open(stack, None, root, os.O_DIRECTORY)
        relative = _repair_unique(home, thread_id)
        if len(args) == 3:
            _repair_check(args[2] == os.path.join(root, relative))
        directory = home
        *folders, name = relative.split("/")
        for part in folders:
            directory = _repair_open(stack, directory, part, os.O_DIRECTORY)
        with _repair_writer(home, thread_id) as before_commit:
            fd = _repair_open(stack, directory, name)
            _repair_lock(fd)
            version = _repair_version(os.fstat(fd))
            current = _repair_read(fd, thread_id)
            backups = _repair_backup_dir(stack, home, action)
            replacement, digest, backup = _repair_snapshot(backups, thread_id, current, action)
            with _repair_stage(directory, replacement, digest) as stage:
                _repair_check(_repair_unique(home, thread_id) == relative, "conflict")
                before_commit()
                _repair_verify_name(None, root, home)
                _repair_verify_name(home, _REPAIR_BACKUPS, backups)
                _repair_verify_name(home, os.path.dirname(relative), directory)
                _repair_unchanged(backups, *backup)
                _repair_install(directory, name, version, stage, digest, current)
            return "repaired" if action == "repair" else "restored"


def _repair_main(args):
    try:
        return _repair_run(args)
    except _RepairStop as error:
        return error.args[0]
    except ValueError as error:
        if str(error) in ("unsupported", "too_large", "no_checkpoint"):
            return str(error)
        return "unsupported"
    except FileNotFoundError:
        return "not_found"
    except (NotADirectoryError, PermissionError):
        return "unsafe"
    except OSError as error:
        return "unsafe" if error.errno == errno.ELOOP else "failed"
    except Exception:
        return "failed"


if __name__ == "__main__":
    print(_repair_main(sys.argv[1:]))

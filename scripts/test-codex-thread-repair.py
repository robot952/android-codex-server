#!/usr/bin/env python3
"""Isolated Linux rollout transaction tests. Never open the caller's Codex home."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
STORAGE = (ROOT / "flutter_app/assets/codex-thread-repair.py").read_text("utf8")
THREAD = "00000000-0000-7000-9000-000000000001"
OTHER = "00000000-0000-7000-9000-000000000002"
HEADER = json.dumps({"type": "session_meta", "payload": {"id": THREAD}}).encode() + b"\n"
ORIGINAL = HEADER + b'{"type":"compacted","payload":{"message":"private-fixture"}}\n'
REPAIRED = ORIGINAL.replace(b"private-fixture", b"fresh-fixture")
STUB = """
def rebuild(original, thread_id):
    return original.replace(b"private-fixture", b"fresh-fixture")
"""


class RepairTransaction(unittest.TestCase):
    def setUp(self):
        previous_mask = os.umask(0o077)
        self.addCleanup(os.umask, previous_mask)
        cache = ROOT / ".workflow-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(prefix="test-repair-", dir=cache)
        self.addCleanup(temp.cleanup)
        self.user = Path(temp.name)
        self.home = self.user / ".codex"
        self.env = {"HOME": str(self.user), "CODEX_HOME": str(self.home)}
        self.locks = self.home / "thread-writer-locks"
        self.locks.mkdir(parents=True)
        self.guard = self.locks / ".coordination.lock"
        self.guard.touch()
        self.writer = self.locks / (THREAD + ".lock")
        self.backups = self.home / ".codex-remote-repairs"
        sessions = self.home / "sessions/2027/01/01"
        sessions.mkdir(parents=True)
        self.target = sessions / f"rollout-2027-01-01T10-11-12-{THREAD}.jsonl"
        self.target.write_bytes(ORIGINAL)
        self.other = Path(str(self.target).replace(THREAD, OTHER))
        self.other.write_bytes(ORIGINAL.replace(THREAD.encode(), OTHER.encode()))

    def invoke(self, action="repair", *, stub=STUB, args=None):
        command = [sys.executable, "-I", "-"]
        command += [THREAD, action, str(self.target)] if args is None else args
        result = subprocess.run(command, env=self.env, cwd=self.user, input=stub + "\n" + STORAGE,
                                capture_output=True, text=True, timeout=5, check=True)
        self.assertEqual(result.stderr, "")
        self.assertRegex(result.stdout, r"^[a-z_]+\n\Z")
        return result.stdout.strip()

    def test_private_byte_exact_backup_and_restore(self):
        self.env.pop("CODEX_HOME")
        old_inode = self.target.stat().st_ino
        self.assertEqual(self.invoke(), "repaired")
        self.assertNotEqual(self.target.stat().st_ino, old_inode)
        self.assertEqual(self.target.read_bytes(), REPAIRED)
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.backups.stat().st_mode & 0o777, 0o700)
        backup, = self.backups.iterdir()
        self.assertEqual(backup.read_bytes(), ORIGINAL)
        self.assertIn(hashlib.sha256(ORIGINAL).hexdigest(), backup.name)
        self.assertIn(hashlib.sha256(REPAIRED).hexdigest(), backup.name)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        inode = backup.stat().st_ino
        self.assertFalse(self.writer.exists())
        self.assertEqual(self.invoke(stub=""), "already_repaired")
        self.assertEqual(self.invoke("restore", stub=""), "restored")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)
        self.assertEqual(self.invoke(args=[THREAD, "repair"]), "repaired")
        self.assertEqual(list(self.backups.iterdir()), [backup])
        self.assertEqual(backup.stat().st_ino, inode)
        self.assertEqual(self.other.read_bytes(), ORIGINAL.replace(THREAD.encode(), OTHER.encode()))
        self.assertEqual(set(self.target.parent.iterdir()), {self.target, self.other})

    def test_restore_requires_unchanged_repaired_bytes_and_backup(self):
        self.assertEqual(self.invoke("restore"), "no_backup")
        self.assertEqual(self.invoke(), "repaired")
        changed = REPAIRED.replace(b"fresh", b"later")
        self.target.write_bytes(changed)
        self.assertEqual(self.invoke("restore"), "conflict")
        self.assertEqual(self.target.read_bytes(), changed)
        self.target.write_bytes(REPAIRED)
        backup, = self.backups.iterdir()
        backup.write_bytes(ORIGINAL + b"{}\n")
        self.assertEqual(self.invoke("restore"), "conflict")
        self.assertEqual(self.target.read_bytes(), REPAIRED)

    def test_both_actions_refuse_busy_native_locks(self):
        for action in ("repair", "restore"):
            for path in (self.guard, self.writer, self.target):
                with path.open("ab") as fd:
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    self.assertEqual(self.invoke(action), "busy")
            self.assertEqual(self.invoke(action), "repaired" if action == "repair" else "restored")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)

    def test_old_lock_layout_is_unsupported(self):
        self.guard.unlink()
        self.assertEqual(self.invoke(), "unsupported")
        self.assertFalse(self.guard.exists())
        self.assertFalse(self.backups.exists())

    def test_home_must_be_explicit_and_resolve_without_links(self):
        link = self.user / "linked-home"
        link.symlink_to(self.home, target_is_directory=True)
        for path in (str(link), ".codex"):
            self.env["CODEX_HOME"] = path
            self.assertEqual(self.invoke(args=[THREAD, "repair"]), "unsafe")
        self.env.clear()
        self.assertEqual(self.invoke(), "unsafe")
        self.assertFalse(self.backups.exists())
        self.assertEqual(self.target.read_bytes(), ORIGINAL)

    def test_target_must_be_unique_and_have_matching_metadata(self):
        self.assertEqual(self.invoke(args=[]), "unsafe")
        self.assertEqual(self.invoke(args=["../" + THREAD, "repair"]), "unsafe")
        self.assertEqual(self.invoke(args=[THREAD, "repair", str(self.other)]), "unsafe")
        self.assertEqual(self.invoke(args=[THREAD, "delete"]), "unsafe")
        duplicate = self.target.parent / self.target.name.replace("10-11-12", "10-11-13")
        duplicate.write_bytes(ORIGINAL)
        self.assertEqual(self.invoke(), "ambiguous")
        duplicate.unlink()
        self.target.write_bytes(self.other.read_bytes())
        self.assertEqual(self.invoke(), "unsafe")
        self.target.unlink()
        self.assertEqual(self.invoke(), "not_found")

    def test_symlinks_hardlinks_and_special_files_refused(self):
        self.target.unlink()
        self.target.symlink_to(self.other)
        self.assertEqual(self.invoke(), "unsafe")
        self.target.unlink()
        os.mkfifo(self.target)
        self.assertEqual(self.invoke(), "unsafe")
        self.target.unlink()
        os.link(self.other, self.target)
        self.assertEqual(self.invoke(), "unsafe")
        self.target.unlink()
        self.target.write_bytes(ORIGINAL)
        self.writer.symlink_to(self.other)
        self.assertEqual(self.invoke(), "unsafe")
        self.writer.unlink()
        self.backups.symlink_to(self.user, target_is_directory=True)
        self.assertEqual(self.invoke(), "unsafe")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)

    def test_nonprivate_backup_directory_is_rejected(self):
        self.backups.mkdir(mode=0o755)
        self.backups.chmod(0o755)
        self.assertEqual(self.invoke(), "unsafe")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)

    def test_oversized_rollout_refused_before_read_or_mutation(self):
        with self.target.open("ab") as fd:
            fd.truncate(64 * 1024 * 1024 + 1)
        self.assertEqual(self.invoke(stub=""), "too_large")
        self.assertFalse(self.backups.exists())

    def test_stale_rollout_and_changed_lock_are_not_overwritten(self):
        for mutation in (
            'os.replace(sys.argv[3] + ".new", sys.argv[3])',
            'os.unlink(os.path.join(os.environ["CODEX_HOME"], "thread-writer-locks", thread_id + ".lock"))',
        ):
            self.target.write_bytes(ORIGINAL)
            Path(str(self.target) + ".new").write_bytes(ORIGINAL)
            result = self.invoke(stub=STUB.replace("    return", f"    {mutation}\n    return"))
            self.assertIn(result, ("conflict", "not_found"))
            self.assertEqual(self.target.read_bytes(), ORIGINAL)
            self.assertFalse(list(self.target.parent.glob(".repair-*")))

    def test_rebuild_errors_do_not_leak_or_replace_original(self):
        for error in ("unsupported", "too_large", "no_checkpoint", "private-fixture"):
            stub = f"def rebuild(original, thread_id): raise ValueError({error!r})"
            result = self.invoke(stub=stub)
            self.assertEqual(result, "unsupported" if error == "private-fixture" else error)
        stub = 'def rebuild(original, thread_id): raise RuntimeError("private-fixture")'
        self.assertEqual(self.invoke(stub=stub), "failed")
        self.assertEqual(self.invoke(stub=f"def rebuild(original, thread_id): return {self.other.read_bytes()!r}"),
                         "unsafe")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)
        self.assertFalse(list(self.backups.iterdir()))

    def test_commit_failure_preserves_original_and_retry_reuses_backup(self):
        stub = STUB + """
def fail_replace(*args, **kwargs):
    raise OSError("private-fixture")
import os
os.replace = fail_replace
"""
        self.assertEqual(self.invoke(stub=stub), "failed")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)
        self.assertFalse(self.writer.exists())
        backup, = self.backups.iterdir()
        self.assertEqual(backup.read_bytes(), ORIGINAL)
        self.assertEqual(self.invoke(), "repaired")
        self.assertEqual(list(self.backups.iterdir()), [backup])

    def test_post_install_error_only_rolls_back_unchanged_files(self):
        stub = STUB + """
import os
installed = False
replace = os.replace
sync = os.fsync
def install(*args, **kwargs):
    global installed
    replace(*args, **kwargs)
    installed = True
def fail_once(fd):
    if installed:
        os.fsync = sync
        # external writer
        raise OSError("private-fixture")
    sync(fd)
os.replace = install
os.fsync = fail_once
"""
        self.assertEqual(self.invoke(stub=stub), "failed")
        self.assertEqual(self.target.read_bytes(), ORIGINAL)
        concurrent = stub.replace("# external writer", 'with open(sys.argv[3], "ab") as f: f.write(b"{}\\n")')
        self.assertEqual(self.invoke(stub=concurrent), "conflict")
        self.assertEqual(self.target.read_bytes(), REPAIRED + b"{}\n")
        self.assertEqual(self.invoke("restore"), "conflict")
        self.assertFalse(list(self.target.parent.glob(".repair-*")))


if __name__ == "__main__":
    unittest.main()

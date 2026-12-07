"""The package replay must detect same-content rewrites."""

import importlib.util
from pathlib import Path
import tempfile
import unittest


REPLAY = Path(__file__).resolve().parents[2] / ".github/omarchy-claude-replay/replay.py"
SPEC = importlib.util.spec_from_file_location("hook_replay", REPLAY)
replay = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(replay)


class HookReplaySnapshotTests(unittest.TestCase):
    def test_snapshot_detects_same_content_backup_replacement(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            backup = root / "settings.json.bak"
            backup.write_bytes(b"unchanged")
            before = replay.snapshot(root)
            staging = root / "replacement"
            staging.write_bytes(backup.read_bytes())
            staging.replace(backup)
            self.assertNotEqual(replay.snapshot(root), before)

    def test_snapshot_detects_mode_change(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            settings = root / "settings.json"
            settings.write_bytes(b"unchanged")
            settings.chmod(0o600)
            before = replay.snapshot(root)
            settings.chmod(0o644)
            self.assertNotEqual(replay.snapshot(root), before)

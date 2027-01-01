#!/usr/bin/env python3
"""In-memory fixtures only. Run via scripts/test-server.sh."""

import json
from pathlib import Path
import runpy
import unittest


ASSETS = Path(__file__).resolve().parents[1] / "flutter_app" / "assets"
rebuild = runpy.run_path(str(ASSETS / "codex-thread-rebuild.py"))["rebuild"]
THREAD = "00000000-0000-7000-9000-000000000001"


def line(kind, payload):
    return json.dumps({"type": kind, "payload": payload}).encode() + b"\n"


HEADER = line("session_meta", {"id": THREAD})
HISTORY = line("response_item", {"type": "message", "role": "user", "content": [
    {"type": "input_image", "image_url": "data:image/png;base64,fixture"}]})
FAILURE = line("event_msg", {"type": "task_complete", "turn_id": "failed"})
SUMMARY = "合成摘要\n不要改变原始角色和消息"
ITEMS = [
    {"type": "additional_tools", "role": "developer", "tools": []},
    {"type": "message", "role": "developer", "content": [
        {"type": "input_text", "text": "fixture instructions"}]},
    {"type": "message", "role": "user", "content": [
        {"type": "input_text", "text": "user input"}]},
    {"type": "message", "role": "user", "content": [
        {"type": "input_text", "text": SUMMARY}]},
]


def compact(**overrides):
    return line("compacted", {
        "message": SUMMARY,
        "replacement_history": ITEMS,
        "replacement_history_metadata": [{"history_sequence": i} for i in range(len(ITEMS))],
        "latest_token_usage_record": {"response_id": "resp_fixture"},
        "compaction_response_id": "resp_fixture",
        **overrides,
    })


class CheckpointTest(unittest.TestCase):
    def test_only_the_latest_pointer_changes(self):
        prefix = HEADER + HISTORY + compact() + HISTORY
        suffix = line("response_item", {"type": "reasoning", "encrypted_content": "opaque"}) + FAILURE
        result = rebuild(prefix + compact() + suffix, THREAD)
        self.assertTrue(result.startswith(prefix))
        self.assertTrue(result.endswith(suffix))
        self.assertEqual(json.loads(result[len(prefix):-len(suffix)]),
                         json.loads(compact(compaction_response_id=None)))

    def test_no_fallback_to_superseded_checkpoint(self):
        for data in [HEADER + HISTORY, HEADER + compact() + compact(compaction_response_id=None)]:
            with self.assertRaisesRegex(ValueError, "no_checkpoint"):
                rebuild(data, THREAD)

    def test_refuse_ambiguous_or_opaque_history(self):
        for bad in [
            compact(replacement_history_metadata=[]),
            compact(message="inconsistent"),
            compact(compaction_response_id=[]),
            compact(replacement_history=[{"type": "compaction", "encrypted_content": "opaque"}],
                    replacement_history_metadata=None),
            compact(replacement_history=ITEMS[:-1] + [dict(ITEMS[-1], role="developer")]),
            compact() + line("event_msg", {"type": "thread_rolled_back"}),
            compact() + line("response_item", {"type": "item_reference"}),
            compact() + b'{"type":"event_msg","type":"compacted","payload":{}}\n',
            compact() + HEADER,
            compact() + b"truncated",
            compact() + b"bad json\n",
        ]:
            with self.subTest(case=bad[:32]), self.assertRaises(ValueError):
                rebuild(HEADER + compact() + bad, THREAD)

    def test_refuse_different_thread(self):
        with self.assertRaises(ValueError):
            rebuild(HEADER + compact(), "different")


if __name__ == "__main__":
    unittest.main()

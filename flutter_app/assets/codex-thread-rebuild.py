"""Offline Codex checkpoint repair. No RPC, model request or filesystem access."""

import json


def _rebuild_require(condition):
    if not condition:
        raise ValueError("unsupported")


def _rebuild_object(pairs):
    # Never silently collapse duplicate keys when serializing the checkpoint.
    result = dict(pairs)
    _rebuild_require(len(result) == len(pairs))
    return result


def _rebuild_check_history(checkpoint):
    # Native text compaction already holds the complete local input for
    # resuming. Keep its exact ordering, instruction roles, item IDs and
    # metadata. Do not turn arbitrary prior responses into instructions.
    history = checkpoint.get("replacement_history")
    metadata = checkpoint.get("replacement_history_metadata")
    summary = checkpoint.get("message")
    _rebuild_require(isinstance(history, list) and history)
    _rebuild_require(metadata is None or
                     (isinstance(metadata, list) and len(metadata) == len(history)))
    _rebuild_require(isinstance(summary, str) and summary.strip())
    for item in history:
        _rebuild_require(isinstance(item, dict))
        if item.get("type") == "additional_tools":
            _rebuild_require(item.get("role") == "developer")
            continue
        _rebuild_require(item.get("type") == "message" and
                         item.get("role") in ("developer", "user", "assistant", "system"))
        content = item.get("content")
        _rebuild_require(isinstance(content, list) and content)
        for part in content:
            _rebuild_require(isinstance(part, dict) and
                             part.get("type") in ("input_text", "output_text", "input_image"))
    _rebuild_require(history[-1].get("role") == "user" and
                     history[-1].get("content") == [{"type": "input_text", "text": summary}])


def rebuild(original: bytes, thread_id: str) -> bytes:
    """Detach only the last effective native text checkpoint from its response."""
    _rebuild_require(original.endswith(b"\n"))
    last = None
    start = 0
    while start < len(original):
        end = original.index(b"\n", start)
        record = json.loads(original[start:end].decode("utf-8"),
                            object_pairs_hook=_rebuild_object)
        _rebuild_require(isinstance(record, dict))
        kind = record.get("type")
        body = record.get("payload")
        _rebuild_require(isinstance(kind, str) and isinstance(body, dict))
        if start == 0 or kind == "session_meta":
            _rebuild_require(start == 0 and kind == "session_meta" and
                             body.get("id") == thread_id)
        if kind == "compacted":
            last = start, end, record
        elif last is not None:
            # A rollback can invalidate even an otherwise valid checkpoint.
            # Never guess which older checkpoint is still effective.
            if kind == "event_msg":
                _rebuild_require(body.get("type") not in
                                 ("thread_rolled_back", "thread_reverted"))
            if kind == "response_item":
                _rebuild_require(body.get("type") not in ("compaction", "item_reference"))
        start = end + 1
    if last is None:
        raise ValueError("no_checkpoint")
    start, end, record = last
    checkpoint = record["payload"]
    ref = checkpoint.get("compaction_response_id")
    if ref is None:
        raise ValueError("no_checkpoint")
    _rebuild_require(isinstance(ref, str) and ref.strip())
    _rebuild_check_history(checkpoint)
    # Token accounting response IDs are historical facts, not continuation
    # pointers. Neither they nor the visible events should be rewritten.
    checkpoint["compaction_response_id"] = None
    encoded = json.dumps(record, ensure_ascii=False, allow_nan=False,
                         separators=(",", ":")).encode("utf-8")
    _rebuild_require(json.loads(encoded) == record)
    return original[:start] + encoded + original[end:]

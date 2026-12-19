#!/usr/bin/env python3
"""PreInvocation hook: snapshot MacShun workspace fingerprint at turn start."""

from __future__ import annotations

import json

from common import (
    baseline_path,
    compute_workspace_fingerprint,
    emit_json,
    read_hook_input,
    repo_root,
    tries_path,
)


def main() -> None:
    payload = read_hook_input()
    # Only snapshot once at the start of a fresh user turn (invocationNum == 0),
    # and never overwrite the baseline while a Stop-gate retry continuation is active.
    if int(payload.get("invocationNum") or 0) != 0:
        emit_json({})
        return
    if tries_path(payload).exists():
        emit_json({})
        return

    root = repo_root()
    fp = compute_workspace_fingerprint(root)
    bp = baseline_path(payload)
    bp.write_text(json.dumps(fp, ensure_ascii=False), encoding="utf-8")
    emit_json({})


if __name__ == "__main__":
    main()

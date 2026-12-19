#!/usr/bin/env python3
"""Stop hook: automatic self-correction gate for MacShun (max 3 retries)."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

from common import (
    baseline_path,
    compute_workspace_fingerprint,
    diff_fingerprints,
    emit_json,
    read_hook_input,
    repo_root,
    tries_path,
)

MAX_RETRIES = 3

CODE_PREFIXES = (
    "Sources/",
    "Tests/",
    "Resources/",
    "Package.swift",
    "scripts/test.sh",
    "scripts/check-l10n.py",
    "scripts/build-app.sh",
)


def _read_tries(path: Path) -> int:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return int(data.get("count", 0))
    except Exception:
        return 0


def _write_tries(path: Path, count: int) -> None:
    if count <= 0:
        path.unlink(missing_ok=True)
    else:
        path.write_text(json.dumps({"count": count}), encoding="utf-8")


def _tail(text: str, max_lines: int = 45, max_chars: int = 3500) -> str:
    lines = [ln for ln in text.strip().splitlines() if ln.strip()]
    if len(lines) > max_lines:
        lines = ["...(前略)..."] + lines[-max_lines:]
    out = "\n".join(lines)
    if len(out) > max_chars:
        out = "...(前略)...\n" + out[-max_chars:]
    return out


def main() -> None:
    payload = read_hook_input()

    # Only gate normal completion; never trap cancellations, errors, budget stops,
    # turns waiting on background tasks/subagents, or nested child subagents.
    reason = str(payload.get("terminationReason") or "NO_TOOL_CALL")
    if reason != "NO_TOOL_CALL":
        emit_json({})
        return
    if payload.get("fullyIdle") is False:
        emit_json({})
        return
    root_conv = str(payload.get("rootConversationId") or "").strip()
    conv = str(payload.get("conversationId") or "").strip()
    if root_conv and conv and root_conv != conv:
        emit_json({})
        return

    tpath = tries_path(payload)
    exec_num = int(payload.get("executionNum") or 0)
    is_continuation = bool(payload.get("continuationActive", False)) or exec_num > 0

    # Hard cap independent of continuationActive so a broken/missing flag can never infinite-loop.
    if exec_num >= MAX_RETRIES:
        _write_tries(tpath, 0)
        emit_json({})
        return

    if not is_continuation:
        _write_tries(tpath, 0)

    bp = baseline_path(payload)
    if not bp.exists():
        emit_json({})
        return

    try:
        before = json.loads(bp.read_text(encoding="utf-8"))
    except Exception:
        emit_json({})
        return

    root = repo_root()
    after = compute_workspace_fingerprint(root)
    changed = diff_fingerprints(before, after)

    if not changed:
        _write_tries(tpath, 0)
        emit_json({})
        return

    touches_code = any(
        p == prefix or p.startswith(prefix)
        for p in changed
        for prefix in CODE_PREFIXES
    )
    check_flag = "--all" if touches_code else "--fast"

    try:
        proc = subprocess.run(
            ["bash", str(root / "scripts/check.sh"), check_flag],
            cwd=str(root),
            capture_output=True,
            text=True,
            timeout=270,
        )
    except subprocess.TimeoutExpired:
        _write_tries(tpath, 0)
        emit_json({})
        return

    if proc.returncode == 0:
        _write_tries(tpath, 0)
        emit_json({})
        return

    tries = max(_read_tries(tpath), exec_num) + 1
    if tries > MAX_RETRIES:
        _write_tries(tpath, 0)
        emit_json({})
        return

    _write_tries(tpath, tries)
    combined = (proc.stdout + "\n" + proc.stderr).strip()
    summary = _tail(combined)
    emit_json(
        {
            "decision": "continue",
            "reason": (
                f"MacShun 自动验收门禁（`scripts/check.sh {check_flag}`）未通过"
                f"（第 {tries}/{MAX_RETRIES} 轮自动纠错）。"
                "请根据下列真实报错修复根因后重试；若遇到外部阻塞请明确说明，不要绕过检查：\n\n"
                f"{summary}"
            ),
        }
    )


if __name__ == "__main__":
    main()

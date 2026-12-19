#!/usr/bin/env python3
"""Shared helpers for MacShun Antigravity lifecycle hooks."""

from __future__ import annotations

import hashlib
import json
import os
import sys
from pathlib import Path
from typing import Any

TRACKED_ROOT_FILES = (
    "Package.swift",
    "AGENTS.md",
    "CLAUDE.md",
    "REVIEW.md",
    "README.md",
    "THIRD_PARTY_NOTICES.md",
)

TRACKED_DIRS = (
    "Sources",
    "Tests",
    "Resources",
    "scripts",
    "docs",
    ".github",
    ".agents",
    ".claude",
)

SKIP_DIR_NAMES = {
    ".git",
    ".build",
    "build",
    "dist",
    "node_modules",
    "__pycache__",
}


def repo_root() -> Path:
    # .agents/hooks/common.py -> repo root is 2 levels up
    return Path(__file__).resolve().parents[2]


def read_hook_input() -> dict[str, Any]:
    try:
        raw = sys.stdin.read()
        return json.loads(raw) if raw.strip() else {}
    except Exception:
        return {}


def emit_json(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def state_dir(payload: dict[str, Any]) -> Path:
    art = str(payload.get("artifactDirectoryPath") or "").strip()
    if art:
        p = Path(art) / "scratch"
    else:
        p = Path("/tmp") / "macshun-hook-state"
    p.mkdir(parents=True, exist_ok=True)
    return p


def baseline_path(payload: dict[str, Any]) -> Path:
    conv = str(payload.get("conversationId") or "default").replace("/", "_")
    return state_dir(payload) / f".macshun_baseline_{conv}.json"


def tries_path(payload: dict[str, Any]) -> Path:
    conv = str(payload.get("conversationId") or "default").replace("/", "_")
    return state_dir(payload) / f".macshun_stop_tries_{conv}.json"


def _file_sig(path: Path) -> str:
    try:
        st = path.stat()
        h = hashlib.sha256()
        h.update(path.read_bytes())
        return f"{st.st_size}:{h.hexdigest()[:16]}"
    except OSError:
        return "missing"


def compute_workspace_fingerprint(root: Path) -> dict[str, str]:
    fp: dict[str, str] = {}
    for name in TRACKED_ROOT_FILES:
        p = root / name
        if p.is_file():
            fp[name] = _file_sig(p)

    for top in TRACKED_DIRS:
        base = root / top
        if not base.exists():
            continue
        for cur_root, dirs, files in os.walk(base):
            dirs[:] = sorted(d for d in dirs if d not in SKIP_DIR_NAMES)
            for fname in sorted(files):
                if fname == ".DS_Store" or fname.endswith(".pyc"):
                    continue
                full = Path(cur_root) / fname
                rel = full.relative_to(root).as_posix()
                fp[rel] = _file_sig(full)

    # Also record build/ top-level entry names so stray build artifacts are noticed
    bdir = root / "build"
    if bdir.is_dir():
        entries = sorted(p.name for p in bdir.iterdir() if p.name != ".DS_Store")
        fp["__build_entries__"] = ",".join(entries)
    return fp


def diff_fingerprints(before: dict[str, str], after: dict[str, str]) -> list[str]:
    changed: list[str] = []
    for k in sorted(set(before) | set(after)):
        if before.get(k) != after.get(k):
            changed.append(k)
    return changed

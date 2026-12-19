#!/usr/bin/env python3
"""PreToolUse hook: deterministic MacShun project safety fence."""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Any

from common import emit_json, read_hook_input, repo_root

WRITE_TOOLS = {
    "write_file",
    "edit_file",
    "write_to_file",
    "replace_file_content",
    "multi_replace_file_content",
}

PROTECTED_GATE_PREFIXES = (
    ".agents/hooks/",
    ".agents/hooks.json",
    ".claude/settings.json",
    ".claude/settings.local.json",
    "scripts/check.sh",
    "scripts/test.sh",
    ".github/workflows/ci.yml",
    ".github/CODEOWNERS",
)

GIT_PREFIX = (
    r"(?:^|[;&|()\n])\s*git"
    r"(?:\s+(?:-[Cc]\s+(?:\"[^\"]+\"|'[^']+'|\S+)|--(?:git-dir|work-tree)(?:=|\s+)\S+|--no-pager|-p|--paginate))*"
    r"\s+"
)


def _unwrap_str(val: Any) -> str:
    if isinstance(val, str):
        s = val.strip()
        if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
            try:
                parsed = json.loads(s)
                if isinstance(parsed, str):
                    return parsed
            except json.JSONDecodeError:
                pass
        return val
    return ""


def _resolve_target(raw_path: str, cwd: Path) -> Path:
    expanded = os.path.expanduser(raw_path)
    p = Path(expanded)
    if not p.is_absolute():
        p = cwd / p
    return Path(os.path.abspath(str(p)))


def _is_within(child: Path, parent: Path) -> bool:
    try:
        child.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def check_file_write(args: dict[str, Any], root: Path, cwd: Path) -> dict[str, Any]:
    raw_path = _unwrap_str(args.get("Path") or args.get("TargetFile") or args.get("AbsolutePath"))
    if not raw_path:
        return {"decision": "allow"}

    target = _resolve_target(raw_path, cwd)
    if not _is_within(target, root):
        return {"decision": "allow"}

    rel = target.resolve(strict=False).relative_to(root.resolve(strict=False)).as_posix()

    if rel == ".git" or rel.startswith(".git/"):
        return {
            "decision": "deny",
            "reason": "安全围栏：禁止直接写入 `.git/` 目录。",
        }

    for prefix in PROTECTED_GATE_PREFIXES:
        if rel == prefix or (prefix.endswith("/") and rel.startswith(prefix)):
            return {
                "decision": "force_ask",
                "reason": f"验收保护：修改门禁或安全钩子文件（{rel}）需由你本人确认，防止自主执行时静默放宽校验。",
            }

    return {"decision": "allow"}


READONLY_GLEANING_DENY_PATTERNS = (
    # Any write/redirect/deploy/service mutation or secret access stays force_ask.
    r"(?:^|[^-\w])(?:\d*>>?)(?!\s*/dev/null\b)",
    r"(?:^|[;&|()\s])(?:tee|rm|mv|cp|chmod|chown|install|mkdir|touch|ln|systemctl|service)\b",
    r"\bsed\s+-[a-zA-Z]*i",
    r"\b(?:deploy/(?:backup|restore|cf-only)\.sh|caddy\s+reload)\b",
    r"\bdocker\s+compose\s+(?:up|build|down|restart|stop|start|rm|run|pull|kill|pause|unpause)\b",
    r"\bdocker\s+(?:rm|rmi|build|run|kill|stop|restart|system\s+prune|builder\s+prune|image\s+prune|volume\s+prune)\b",
    r"(?:/|^|\s)\.env(?:\b|\.)|\.data/|find-generic-password|id_ed25519",
)
SQL_MUTATION_RE = re.compile(
    r"\b(?:INSERT|UPDATE|DELETE|ALTER|DROP|TRUNCATE|CREATE|GRANT|REVOKE|COPY|VACUUM|REINDEX|CLUSTER|MERGE)\b",
    re.IGNORECASE,
)


def _is_readonly_gleaning_ssh(cmd: str) -> bool:
    """Fail-closed check: allow only strictly read-only ssh inspections of /opt/gleaning."""
    # Never auto-allow scp, rsync (even dry-run), or multi-command pipelines containing them.
    if re.search(r"(?:^|[;&|()\n])\s*(?:scp|rsync)\b", cmd):
        return False
    if not re.search(r"(?:^|[;&|()\n])\s*ssh\b", cmd):
        return False
    for pattern in READONLY_GLEANING_DENY_PATTERNS:
        if re.search(pattern, cmd, re.IGNORECASE):
            return False
    if re.search(r"\bpsql\b", cmd, re.IGNORECASE):
        if not re.search(r"\bBEGIN\s+READ\s+ONLY\b", cmd, re.IGNORECASE):
            return False
        if SQL_MUTATION_RE.search(cmd):
            return False
    return True


def check_command(args: dict[str, Any]) -> dict[str, Any]:
    cmd = _unwrap_str(args.get("CommandLine") or args.get("command"))
    if not cmd:
        return {"decision": "allow"}

    # Hard deny: destructive git (anchored to command start, supports `git -C ...`)
    if re.search(GIT_PREFIX + r"reset\b[^\n;&|]*--hard\b", cmd) or re.search(
        GIT_PREFIX + r"clean\b[^\n;&|]*-[a-zA-Z]*f", cmd
    ):
        return {
            "decision": "deny",
            "reason": "MacShun 安全围栏：禁止运行 `git reset --hard` 或 `git clean -f` 抹除未提交改动。",
        }

    # Hard deny: recursively deleting repo archives, sibling sub-repo, or .git (bounded to one command)
    if re.search(
        r"(?:^|[;&|()\n])\s*rm\s+-[a-zA-Z]*r[a-zA-Z]*\s+[^\n;&|]*(?:macshun-资料|gleaning-web|\.git(?:\s|/|$|[;&|]))",
        cmd,
    ):
        return {
            "decision": "deny",
            "reason": "MacShun 安全围栏：禁止递归删除本地归档、子仓库 `gleaning-web` 或 `.git`。",
        }

    # Force ask: release / push / production deploy
    if re.search(
        r"(?:^|[;&|()\n])\s*(?:(?:bash\s+|sh\s+)?(?:\./)?scripts/release\.sh\s+--publish|gh\s+release\s+(?:create|delete|upload))\b",
        cmd,
    ):
        return {
            "decision": "force_ask",
            "reason": "MacShun 发布边界（AGENTS.md）：创建或修改 GitHub Release 必须由你确认。",
        }

    if re.search(GIT_PREFIX + r"push\b", cmd):
        return {
            "decision": "force_ask",
            "reason": "MacShun 仓库边界：向远端推送（`git push`）前必须由你确认。",
        }

    if re.search(r"(?:^|[;&|()\n])\s*(?:ssh|scp|rsync)\b[^\n;&|]*/opt/gleaning", cmd):
        if not _is_readonly_gleaning_ssh(cmd):
            return {
                "decision": "force_ask",
                "reason": "MacShun 生产边界（AGENTS.md）：修改或部署 `/opt/gleaning` 生产环境必须由你确认。",
            }

    return {"decision": "allow"}


def main() -> None:
    payload = read_hook_input()
    tool_call = payload.get("toolCall") or {}
    tool_name = str(tool_call.get("name") or "").lower()
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}

    root = repo_root()
    raw_cwd = payload.get("cwd")
    cwd = Path(raw_cwd) if isinstance(raw_cwd, str) and raw_cwd.strip() else root

    if tool_name in WRITE_TOOLS:
        emit_json(check_file_write(args, root, cwd))
        return
    if tool_name == "run_command":
        emit_json(check_command(args))
        return

    emit_json({"decision": "allow"})


if __name__ == "__main__":
    main()

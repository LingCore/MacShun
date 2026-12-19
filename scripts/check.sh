#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Mac顺 统一验收门禁（支持本地增量、全量/CI、安装一致性校验与 Claude Code Stop Hook）。
#
# 用法：
#   scripts/check.sh                  默认增量检查（按 git 改动决定是否跑 l10n / 单测）
#   scripts/check.sh --fast           只跑静态不变量 + l10n + 卫生检查（跳过单测）
#   scripts/check.sh --all            全量静态检查 + l10n + 全量单测 + 卫生检查
#   scripts/check.sh --ci             GitHub Actions macOS CI 全量检查（含 swift build）
#   scripts/check.sh --verify-install 核对 /Applications/Mac顺.app 与 build 产物及运行进程一致
#   scripts/check.sh --claude-hook    Claude Code Stop Hook 适配（失败输出 stderr 并 exit 2，上限 3 轮）

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

MODE="auto"
for arg in "$@"; do
    case "$arg" in
        --fast) MODE="fast" ;;
        --all) MODE="all" ;;
        --ci) MODE="ci" ;;
        --verify-install) MODE="verify-install" ;;
        --claude-hook) MODE="claude-hook" ;;
        -h|--help)
            sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "未知参数：${arg}（支持 --fast / --all / --ci / --verify-install / --claude-hook）" >&2
            exit 2
            ;;
    esac
done

verify_install() {
    local built="$ROOT/build/Mac顺.app"
    local installed="/Applications/Mac顺.app"
    local bin_rel="Contents/MacOS/MacShun"

    [[ -d "$built" ]] || { echo "[FAIL] 缺少构建产物：${built}（请先运行 scripts/build-app.sh）" >&2; return 1; }
    [[ -d "$installed" ]] || { echo "[FAIL] 缺少已安装应用：${installed}（请运行 scripts/build-app.sh --install）" >&2; return 1; }

    local h_built h_inst
    h_built="$(shasum -a 256 "$built/$bin_rel" | awk '{print $1}')"
    h_inst="$(shasum -a 256 "$installed/$bin_rel" | awk '{print $1}')"
    if [[ "$h_built" != "$h_inst" ]]; then
        echo "[FAIL] 安装包与构建产物二进制不一致：" >&2
        echo "  build:     $h_built" >&2
        echo "  installed: $h_inst" >&2
        return 1
    fi

    codesign --verify --strict "$built"
    codesign --verify --strict "$installed"

    local procs
    procs="$(pgrep -x MacShun || true)"
    if [[ -z "$procs" ]]; then
        echo "[FAIL] 未检测到正在运行的 MacShun 进程（请确认已启动 /Applications/Mac顺.app）" >&2
        return 1
    fi
    local pid cmd
    for pid in $procs; do
        cmd="$(ps -p "$pid" -o command= || true)"
        if [[ "$cmd" != "$installed/$bin_rel"* ]]; then
            echo "[FAIL] 运行中的 MacShun（PID ${pid}）并非来自安装目录：${cmd}" >&2
            return 1
        fi
    done

    echo "[PASS] 安装一致性校验通过（SHA-256: ${h_inst:0:16}...，签名有效，运行进程来自 ${installed}）"
}

run_static_and_hygiene() {
    python3 - "$ROOT" "$MODE" <<'PY'
import pathlib, plistlib, re, subprocess, sys

root = pathlib.Path(sys.argv[1])
mode = sys.argv[2]
errors: list[str] = []

def run_git(args):
    r = subprocess.run(["git", "-C", str(root), "-c", "core.quotepath=false", *args], capture_output=True, text=True)
    return r.stdout.splitlines() if r.returncode == 0 else []

def parse_porcelain_paths(lines):
    out = []
    for ln in lines:
        if len(ln) < 4:
            continue
        p = ln[3:].strip()
        if " -> " in p:
            p = p.split(" -> ", 1)[1]
        out.append(p.strip('"'))
    return out

# 1. SPDX header on every Swift file under Sources/ and Tests/
missing_spdx = []
for base in (root / "Sources", root / "Tests"):
    if not base.exists():
        continue
    for f in sorted(base.rglob("*.swift")):
        lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
        if not lines or "SPDX-License-Identifier: MIT" not in lines[0]:
            missing_spdx.append(str(f.relative_to(root)))
if missing_spdx:
    errors.append("缺少首行 `// SPDX-License-Identifier: MIT`：" + ", ".join(missing_spdx[:10]))

# 2. Ban @State in Sources/ Swift code (CLT lacks Swift macro plugins; ignore comments & strings)
state_hits = []
sources_dir = root / "Sources"
if sources_dir.exists():
    for f in sorted(sources_dir.rglob("*.swift")):
        in_block_comment = False
        for idx, raw_line in enumerate(f.read_text(encoding="utf-8", errors="ignore").splitlines(), 1):
            line = raw_line
            if in_block_comment:
                if "*/" in line:
                    line = line.split("*/", 1)[1]
                    in_block_comment = False
                else:
                    continue
            while "/*" in line:
                pre, rest = line.split("/*", 1)
                if "*/" in rest:
                    line = pre + " " + rest.split("*/", 1)[1]
                else:
                    line = pre
                    in_block_comment = True
                    break
            code = line.split("//", 1)[0]
            code = re.sub(r'"(?:\\.|[^"\\])*"', '""', code)
            if re.search(r"@State\b", code):
                state_hits.append(f"{f.relative_to(root)}:{idx}")
if state_hits:
    errors.append("Sources/ 禁止使用 `@State`（CLT 缺宏插件，请改用 @StateObject/@ObservedObject/Binding）：" + ", ".join(state_hits[:10]))

# 3. Bundle ID & signing identity guard
info_plist = root / "Resources/Info.plist"
active_version = ""
if info_plist.exists():
    plist_txt = info_plist.read_text(encoding="utf-8", errors="ignore")
    if "io.github.lingcore.winshun" not in plist_txt:
        errors.append("Resources/Info.plist 缺少预期 Bundle ID `io.github.lingcore.winshun`（修改会破坏系统权限与自更新）")
    try:
        active_version = str(plistlib.loads(info_plist.read_bytes()).get("CFBundleShortVersionString", "")).strip()
    except Exception:
        pass
build_sh = root / "scripts/build-app.sh"
if build_sh.exists():
    build_txt = build_sh.read_text(encoding="utf-8", errors="ignore")
    if 'IDENTITY="WinShun Development"' not in build_txt:
        errors.append('scripts/build-app.sh 缺少预期签名证书 `IDENTITY="WinShun Development"`')

# 4. Secret scan across all tracked files (in --all/--ci) or modified + untracked files (in auto/fast)
secret_patterns = [
    ("Google API Key", re.compile(r"\bAIzaSy[0-9A-Za-z_-]{33}\b")),
    ("GitHub Token", re.compile(r"\b(?:ghp_[0-9A-Za-z]{36}|github_pat_[0-9A-Za-z_]{50,})\b")),
    ("API Secret Key", re.compile(r"\bsk-(?:proj-|ant-|live-)?[A-Za-z0-9]{24,}\b")),
    ("Private Key Block", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |)PRIVATE KEY-----")),
]
TEXT_EXTS = {
    ".swift", ".py", ".sh", ".md", ".json", ".yml", ".yaml", ".plist",
    ".strings", ".txt", ".toml", ".ts", ".js", ".mjs", ".css", ".html", ".svg",
}
SCAN_SKIP_FILES = {"scripts/check.sh"}

if mode in ("all", "ci"):
    scan_candidates = run_git(["ls-files"])
    scan_candidates += run_git(["ls-files", "--others", "--exclude-standard", "--", "Sources", "Tests", "Resources", "scripts", "docs", ".github", ".agents", ".claude"])
else:
    scan_candidates = parse_porcelain_paths(run_git(["status", "--porcelain"]))

for rel in sorted(set(scan_candidates)):
    if rel in SCAN_SKIP_FILES:
        continue
    p = root / rel
    if not p.is_file():
        continue
    if p.suffix.lower() not in TEXT_EXTS and p.name not in ("CODEOWNERS", "LICENSE"):
        continue
    try:
        if p.stat().st_size > 2_000_000:
            continue
        text = p.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        continue
    for label, pat in secret_patterns:
        if pat.search(text):
            errors.append(f"疑似凭据/密钥泄漏（{label}）出现在 {rel}")

# 5. Workspace hygiene: build/ may only keep Mac顺.app; docs/ may not have untracked temp artifacts
build_dir = root / "build"
if build_dir.exists():
    stray_build = [p.name for p in sorted(build_dir.iterdir()) if p.name not in ("Mac顺.app", ".DS_Store")]
    if stray_build:
        errors.append("build/ 遗留临时文件（仅允许保留 Mac顺.app）：" + ", ".join(stray_build))

untracked_docs = run_git(["ls-files", "--others", "--exclude-standard", "--", "docs/"])
stray_docs = [
    f for f in untracked_docs
    if pathlib.Path(f).suffix.lower() in {".log", ".json", ".png", ".sh", ".py", ".tmp"}
]
if stray_docs:
    errors.append("docs/ 遗留未追踪的临时验证文件：" + ", ".join(stray_docs[:10]))

# 6. Release notes format sanity check (v0.2.0+ or changed release notes; v0.1.0 predates Updater.swift)
rn_dir = root / "docs/release-notes"
if rn_dir.exists():
    changed_rns = parse_porcelain_paths(run_git(["status", "--porcelain", "--", "docs/release-notes/"]))
    targets = set()
    for rel in changed_rns:
        targets.add(root / rel)
    if mode in ("all", "ci"):
        for rn in sorted(rn_dir.glob("v*.md")):
            if rn.name != "v0.1.0.md":
                targets.add(rn)
        if active_version and (rn_dir / f"v{active_version}.md").exists():
            targets.add(rn_dir / f"v{active_version}.md")
    for rn in sorted(targets):
        if rn.exists() and rn.is_file() and rn.name != "v0.1.0.md":
            txt = rn.read_text(encoding="utf-8", errors="ignore")
            if "## 新功能 · What's new" not in txt:
                errors.append(f"{rn.relative_to(root)} 缺少 Updater.swift 依赖的标题 `## 新功能 · What's new`")

if errors:
    for e in errors:
        print(f"[FAIL] {e}", file=sys.stderr)
    sys.exit(1)

print("[PASS] 静态不变量与工作区卫生检查通过")
PY
}

detect_changed_scopes() {
    python3 - "$ROOT" <<'PY'
import pathlib, subprocess, sys

root = pathlib.Path(sys.argv[1])
r = subprocess.run(["git", "-C", str(root), "-c", "core.quotepath=false", "status", "--porcelain"], capture_output=True, text=True)
changed = []
for ln in r.stdout.splitlines():
    if len(ln) < 4:
        continue
    path = ln[3:].strip()
    if " -> " in path:
        path = path.split(" -> ", 1)[1]
    path = path.strip('"')
    changed.append(path)

need_l10n = any(p.startswith(("Sources/", "Resources/", "scripts/check-l10n.py")) for p in changed)
need_tests = any(p.startswith(("Sources/", "Tests/", "Resources/", "Package.swift", "scripts/test.sh")) for p in changed)
print(f"need_l10n={1 if need_l10n else 0}")
print(f"need_tests={1 if need_tests else 0}")
PY
}

run_pipeline() {
    local failures=()
    local need_l10n=1
    local need_tests=1

    if [[ "$MODE" == "auto" ]]; then
        eval "$(detect_changed_scopes)"
    elif [[ "$MODE" == "fast" ]]; then
        need_l10n=1
        need_tests=0
    fi

    if ! run_static_and_hygiene; then
        failures+=("static-and-hygiene")
    fi

    if [[ "$need_l10n" == "1" ]]; then
        if ! python3 scripts/check-l10n.py; then
            failures+=("check-l10n")
        else
            echo "[PASS] scripts/check-l10n.py"
        fi
    else
        echo "[SKIP] scripts/check-l10n.py（本轮未改 Sources/ 或 Resources/）"
    fi

    if [[ "$need_tests" == "1" ]]; then
        if [[ "$MODE" == "auto" && ${#failures[@]} -gt 0 ]]; then
            echo "[SKIP] scripts/test.sh（静态或 l10n 检查已失败，先修复后再跑单测）"
        elif ! bash scripts/test.sh; then
            failures+=("scripts/test.sh")
        else
            echo "[PASS] scripts/test.sh"
        fi
    else
        echo "[SKIP] scripts/test.sh（模式=${MODE} 或未改代码）"
    fi

    if [[ "$MODE" == "ci" ]]; then
        if ! swift build; then
            failures+=("swift build")
        else
            echo "[PASS] swift build"
        fi
    fi

    if [[ ${#failures[@]} -gt 0 ]]; then
        echo "" >&2
        echo "门禁未通过：${failures[*]}" >&2
        return 1
    fi
    echo "[PASS] MacShun check.sh 全部通过（模式：${MODE}）"
}

if [[ "$MODE" == "verify-install" ]]; then
    verify_install
    exit $?
fi

if [[ "$MODE" == "claude-hook" ]]; then
    # Read optional Claude Code Stop hook JSON from stdin for per-session retry isolation
    HOOK_SESSION="default"
    HOOK_ACTIVE="false"
    if [[ ! -t 0 ]]; then
        eval "$(python3 - <<'PY'
import json, re, sys
raw = sys.stdin.read()
sid = "default"
active = "false"
try:
    d = json.loads(raw) if raw.strip() else {}
    s = re.sub(r"[^A-Za-z0-9_.-]", "_", str(d.get("session_id") or d.get("sessionId") or "default"))
    if s:
        sid = s[:64]
    if d.get("stop_hook_active") or d.get("stopHookActive"):
        active = "true"
except Exception:
    pass
print(f"HOOK_SESSION={sid}")
print(f"HOOK_ACTIVE={active}")
PY
)"
    fi

    TRIES_FILE="/tmp/macshun-claude-check-${HOOK_SESSION}.tries"
    if [[ "$HOOK_ACTIVE" != "true" && ! -t 0 ]]; then
        rm -f "$TRIES_FILE"
    fi

    LOG_FILE="$(mktemp -t macshun-check)"
    trap 'rm -f "$LOG_FILE"' EXIT
    MODE="auto"
    if run_pipeline >"$LOG_FILE" 2>&1 < /dev/null; then
        rm -f "$TRIES_FILE"
        exit 0
    fi
    echo try >> "$TRIES_FILE"
    if [[ "$(wc -l < "$TRIES_FILE")" -gt 3 ]]; then
        rm -f "$TRIES_FILE"
        echo '{"systemMessage": "scripts/check.sh is still failing after three tries"}'
        exit 0
    fi
    echo "scripts/check.sh failed:" >&2
    tail -n 80 "$LOG_FILE" | tail -c 8000 >&2
    echo "If a check is wrong or you cannot reach something, stop and explain the blocker instead of working around it." >&2
    echo "Checks failed"
    exit 2
fi

run_pipeline

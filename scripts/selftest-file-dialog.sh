#!/bin/bash
# SPDX-License-Identifier: MIT
# 需要已授权辅助功能的工作版。仅在独立的临时文件面板中测试。
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build/Mac顺.app"
test_tmp=${TMPDIR:-/tmp}
tmp=$(mktemp -d "${test_tmp%/}/macshun-dialog-test.XXXXXX")
fixture="$tmp/DialogFixture.app"
mkdir -p "$fixture/Contents/MacOS"
cat > "$fixture/Contents/Info.plist" <<'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.lingcore.qa.dialogfixture</string>
<key>CFBundleExecutable</key><string>DialogFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
was_running=0
finder_window=""
close_finder_window() {
    if [[ -n "$finder_window" ]]; then
        osascript -e "tell application \"Finder\" to close Finder window id $finder_window" >/dev/null || true
        finder_window=""
    fi
}
cleanup() {
    if [[ -n "${session:-}" ]]; then touch "$session/stop"; fi
    if [[ -n "${host_job:-}" ]]; then wait "$host_job" || true; fi
    close_finder_window
    /usr/bin/find "$tmp" -depth -delete
    if [[ "$was_running" == 1 ]] && ! pgrep -x MacShun >/dev/null; then open -ng "$app"; fi
}
trap cleanup EXIT
swiftc scripts/fixtures/FileDialog.swift -o "$fixture/Contents/MacOS/DialogFixture"
codesign --force --sign - "$fixture"

# 存在另一份常用版本时，直接呼出被测实例的面板，避免全局双击 Ctrl 抢焦点。
summon_args=()
for pid in $(pgrep -x MacShun || true); do
    [[ "$(ps -p "$pid" -o command=)" != *--*test* ]] || { echo "其他自测正在运行"; exit 1; }
    if [[ "$(ps -p "$pid" -o comm=)" != "$app/Contents/MacOS/MacShun" ]]; then
        summon_args=(--isolated-summon)
    fi
done
for pid in $(pgrep -x MacShun || true); do
    [[ -z "${summon_args[0]:-}" ]] || break
    [[ "$(ps -p "$pid" -o comm=)" == "$app/Contents/MacOS/MacShun" ]] || continue
    was_running=1
    kill -TERM "$pid"
    for ((i=0; i<50; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null; then echo "工作版仍在运行"; exit 1; fi
done
for mode in open open-sheet save save-sheet open-finder save-finder-sheet; do
    session="$tmp/$mode"
    folder="$session/项目 资料"
    mkdir -p "$session/起点" "$folder"
    file="$folder/报价.txt"
    # 存储常见于刚建好的空目录，不能靠读取目录内第一项推断其位置。
    if [[ "$mode" != save-finder-sheet ]]; then touch "$file"; fi
    case "$mode" in open|save-sheet) query="$file";; *) query="$folder";; esac
    finder_args=()
    if [[ "$mode" == *finder* ]]; then
        finder_window=$(osascript - "$folder" <<'APPLESCRIPT'
on run argv
    set destination to (POSIX file (item 1 of argv)) as alias
    tell application "Finder"
        set testWindow to make new Finder window to destination
        activate
        return id of testWindow
    end tell
end run
APPLESCRIPT
)
        [[ "$finder_window" =~ ^[0-9]+$ ]]
        finder_args=(--from-finder)
    fi
    open -n -W --stdout "$session/host.log" "$fixture" --args "$mode" "$session" &
    host_job=$!
    open -ng -W --stdout "$session/test.log" "$app" --args --self-test-file-dialog "$query" "$session/arrived" \
        ${summon_args[@]+"${summon_args[@]}"} ${finder_args[@]+"${finder_args[@]}"}
    cat "$session/test.log"
    grep -q "失败 0 项" "$session/test.log"
    for ((i=0; i<50; i++)); do [[ -f "$session/arrived" ]] && break; sleep 0.1; done
    [[ -f "$session/arrived" ]] && ! grep -q 'Unexpected submission' "$session/host.log" || { echo "$mode: 目录、文件名或面板状态有误"; exit 1; }
    touch "$session/stop"; wait "$host_job"; host_job=""
    close_finder_window
    echo "$mode: 已到达目标目录，原面板等待确认。"
done

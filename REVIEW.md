# Review Instructions (MacShun)

Failure in this repo means **locking up or dropping the user's system-wide keyboard/mouse input, crashing from cross-thread AppKit/EventTap races, draining battery or leaking child processes in the background, breaking existing user Accessibility/Screen-Recording grants or in-place self-updates, or leaking private local data into a public repo**. Any bug with those consequences is always **Important**.

## Review rules

- Every claim about behavior must cite an exact `file:line` as evidence.
- If a bug is part of a wider pattern (e.g., an unlocked shared field, a missing main-thread hop, a leaked subprocess), flag every instance in the diff so the whole class gets fixed at once.
- When `EventTapService`, CGEvent callbacks, or input-source switching change: verify `Locked` synchronization, zero AppKit/TIS calls off the main thread, fast non-blocking tap callback paths, and clean tap re-enable on timeout.
- When `Updater.swift`, `Info.plist`, `build-app.sh`, or `release.sh` change: verify Bundle ID (`io.github.lingcore.winshun`), signing identity (`WinShun Development`), signature verification before replacement, and release-note parser compatibility.
- When clipboard, OCR, file indexing, or window/capture loops change: check idle CPU/wakeups, child-process reaping/cancellation, memory bounds on large payloads, and zero private user paths/samples in code or fixtures.
- When tests change: confirm no existing assertion was silently weakened or dropped just to turn the suite green.
- Skip `Package.resolved`, binary assets, and anything `scripts/check.sh` / CI already checks (SPDX headers, `@State` ban, `check-l10n.py`, unit test pass/fail).
- Style and naming suggestions are a **Nit**. Report **five of those at most**.

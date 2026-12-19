---
name: verify
description: >-
  Verify MacShun changes by running the right level of automated checks, real
  app packaging/install parity, interactive macOS selftests when needed, and a
  fresh-context review against REVIEW.md before reporting done.
---

# Verify MacShun Changes

Match verification cost to what actually changed so fast iterations stay fast while risky subsystems get real macOS proof.

## 1. Automated Gate (Every Change)

```bash
scripts/check.sh                 # Diff-aware: static invariants + l10n + unit tests + hygiene
scripts/test.sh --filter <Suite> # Fast inner loop while iterating on one module
scripts/check.sh --all           # Full check matching CI
```

## 2. Real App Install & Process Parity (Every Client-Visible Change)

After unit tests and `check-l10n.py` pass:

```bash
scripts/build-app.sh --install
scripts/check.sh --verify-install
```

`--verify-install` confirms:
1. `build/Mac顺.app` and `/Applications/Mac顺.app` have identical binary SHA-256 hashes.
2. Both pass `codesign --verify --strict`.
3. Every running `MacShun` process originates from `/Applications/Mac顺.app`.

## 3. Interactive macOS Selftests (Only When Touching These Subsystems)

These scripts simulate real keyboard/mouse input and briefly restart the running app — run only the matching suite when its subsystem changed:

| Changed subsystem | Command |
| :--- | :--- |
| Event tap, keyboard/mouse remap, terminal/composition, window snap, search, gleaning | `scripts/selftest.sh` (or targeted sub-suite) |
| Permission / Accessibility onboarding guide window | `scripts/guide-test.sh` |
| Native open/save panel jump (`NSOpenPanel` / `NSSavePanel`) | `scripts/selftest-file-dialog.sh` |
| Self-update feed, signature verification, in-place app swap | `scripts/update-test.sh` |

## 4. Fresh-Context Diff Review (Multi-File or High-Risk Changes)

Before finalizing non-trivial changes (especially `EventTapService`, concurrency, capture/clipboard background workers, updater, or release scripts), launch a read-only `research` subagent with the `git diff` and ask it to audit against [REVIEW.md](../../../REVIEW.md) — fix valid findings once and report any intentionally deferred items with reasons.

## 5. Clean-Up Before Handoff

- Ensure `build/` holds only `Mac顺.app` and `docs/` has no untracked `.log`, `.json`, `.png`, or temporary scripts.
- Include the exact commands run and their real pass/fail outcomes in your handoff message.

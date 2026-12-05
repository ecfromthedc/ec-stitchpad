# pro3-F3: Join Name Validation — Fix Evidence

**Frozen SHA:** `c15fb9e`  
**Worktree:** `/Users/ecfromthedc/dev/agents/stitchpad-wt/pro3-f3`  
**Date:** 2026-08-04

## Defect

`join` had no name validation before `c15fb9e`. The `[a-zA-Z0-9_-]` allowlist
existed in `rename` (~line 457) but was absent from `join` (~line 295). The
duplicate guard (`sp_user_exists` → `tolower`) cannot normalize unicode, so
homoglyph/combining-form variants silently created ghost roster rows:

- `davé` and `dáve` → tolower does NOT equate these (different UTF-8 bytes)
- `Alice` and `alice` → tolower catches this, but only the duplicate guard
- Fullwidth ASCII, combining-form, and confusable letterforms all bypass

**tolower proof:**
```
davé = 64 61 76 c3 a9  (é = U+00E9)
dáve = 64 c3 a1 76 65  (á = U+00E1)
  → DIFFERENT after tr '[:upper:]' '[:lower:]'
  → sp_user_exists returns "not in roster" for the variant
  → join creates a second ghost row
```

## Fix (2 edits, `tool/bin/stitchpad` lines 310-319)

1. **Allowlist**: `case "$who" in *[!a-zA-Z0-9_-]*)` rejects any name
   containing non-ASCII, spaces, punctuation, or other characters. Same
   pattern as `rename` at line 457.

2. **Pre-lock duplicate check**: `if sp_user_exists "$who"` before
   acquiring the lock. Spurious re-joins exit 0 (idempotent). Case
   variants (`Alice` vs `alice`) are caught here via tolower. Unicode
   confusables never reach this check — the allowlist blocks them first.

   An under-lock revalidation (lines 327-331) provides double-check
   safety against TOCTOU races.

## Gate: `test/roster-validation-gate.sh` (F3 assertions)

```
=== F3: join name validation ===
  PASS F3a: unicode name 'davé' rejected by allowlist
  PASS F3b: case-variant 'Alice' refused (alice already in roster)
  PASS F3c: extended-ascii 'dáve' rejected by allowlist
  PASS F3d: valid name 'bob' joined successfully
  PASS F3e: roster has exactly 3 members (no ghost rows)
  PASS F3f: re-join of existing member is idempotent (exit 0)
```

## Mutant-Proof

Removing both the allowlist and the duplicate check from `join` would
allow `davé`, `dáve`, and `Alice` to all join alongside `alice`,
creating 4 roster rows from what should be 1 member. The tolower-based
`sp_user_exists` cannot equate unicode confusables — only the allowlist
stops them. Without it, every homoglyph variant becomes a distinct ghost
row.

## Tripwire Pillar Table (solo runs, all clean)

| SUITE                                  | BASELINE | OBSERVED | STATUS |
|----------------------------------------|----------|----------|--------|
| pro5-tier1-mutant-gates.sh             | 15 pass  | 15 pass (0 fail) | GREEN  |
| roster-recovery-guard-regression.sh    | 21 pass  | 21 pass (0 fail) | GREEN  |
| recover-migrated-pad.sh                | 40 pass  | 40 pass (0 fail) | GREEN  |
| recovery-hardening3-regression.sh      | 67 pass  | 67 pass (0 fail) | GREEN  |

All four pillar suites pass solo. The `regression-tripwire` wrapper shows
intermittent CRASHED for roster-recovery-guard and recovery-hardening3 due
to external watcher crossfire (stale processes from other worktrees sending
SIGKILL during concurrent suite runs) — a known infrastructure issue, not
a code regression.

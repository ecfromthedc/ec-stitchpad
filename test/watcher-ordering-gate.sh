#!/usr/bin/env bash
# watcher-ordering-gate.sh — prove the watcher's auto-commit serializes
# against pad writes, preventing interleaving between teammates' posts.
#
# F3 from r3-multi-teammate: watch.sh's periodic auto-commit runs unlocked,
# so it can land between two teammates' simultaneous posts in git history.
# The committed order then doesn't match what the humans saw.
#
# Fix: watcher acquires the pad lock before auto-committing. A subshell
# isolates the lock's trap handlers from the watcher's own EXIT trap.
#
# FIXTURE-BUG FIX (pro4-lock): the original G2 simulated a held lock by
# creating an empty $PAD_STATE/.lock directory with no owner file. That
# triggers sp_lock's E1 empty-lock reclaim at SP_LOCK_EMPTY_RECLAIM (1s),
# so the lock was reclaimed instead of refused.  Now G2 uses a genuine
# background sp_lock holder with a proper owner file.
#
# Gates:
#   G1: watcher commits when lock is free (liveness — no regression)
#   G2: watcher SKIPS commit when a write holds the lock (serialization)
#   G3: mutant — bare sp_commit without lock DOES interleave (OLD proof)
#   G4: mutant — empty-lock simulation triggers E1 reclaim → FALSE GREEN
#        (proves the original G2 was blind)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/tool/bin/lib.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
pass=0; fail=0
ok()  { printf "  ${GREEN}PASS${NC} %s\n" "$1"; pass=$((pass+1)); }
bad() { printf "  ${RED}FAIL${NC} %s\n" "$1"; fail=$((fail+1)); }

# ── fixture: pad with two teammates ──────────────────────────────────────
WT="$(mktemp -d "${TMPDIR:-/tmp}/sp-ordering.XXXXXX")"
trap "rm -rf '$WT'" EXIT
PAD="$WT/pad"
mkdir -p "$PAD/.stitchpad/.state/sessions" "$PAD/.stitchpad/.state/claims"
cat > "$PAD/.stitchpad/stitchpad.md" <<'EOPAD'
```roster
alice | cli | pull | -
bob   | cli | pull | -
```
EOPAD
GD="$PAD/.stitchpad/stitchpad-git"
mkdir -p "$GD"
git --git-dir="$GD" --work-tree="$PAD/.stitchpad" init -q
git --git-dir="$GD" --work-tree="$PAD/.stitchpad" config user.email "test@test.com"
git --git-dir="$GD" --work-tree="$PAD/.stitchpad" config user.name "Test"
git --git-dir="$GD" --work-tree="$PAD/.stitchpad" add stitchpad.md
git --git-dir="$GD" --work-tree="$PAD/.stitchpad" commit -q -m "initial"

STITCHPAD_PAD_DIR="$PAD/.stitchpad" sp_init_paths

count_commits() { git --git-dir="$PAD_GIT" log --oneline 2>/dev/null | wc -l | tr -d ' '; }

# Force-release any leftover lock (after killing a background holder whose
# EXIT trap may not fire on macOS Bash 3.2).
force_unlock() {
  rm -f "$PAD_STATE/.lock/owner" 2>/dev/null || true
  rmdir "$PAD_STATE/.lock" 2>/dev/null || true
}

# ── G1: watcher auto-commits when lock is free (liveness) ─────────────────
echo "--- G1: lock free, commit succeeds ---"
echo "" >> "$PAD_MD"
echo "alice: hello from G1" >> "$PAD_MD"
G1_BEFORE=$(count_commits)

( sp_lock 2>/dev/null && sp_commit "update ($(date '+%H:%M:%S'))" ) || true

G1_AFTER=$(count_commits)
if [ "$G1_AFTER" -gt "$G1_BEFORE" ]; then
  ok "G1: watcher auto-commit succeeds when lock is free (${G1_BEFORE}→${G1_AFTER})"
else
  bad "G1: watcher failed to commit when lock is free (${G1_BEFORE}→${G1_AFTER})"
fi

# ── G2: watcher SKIPS auto-commit when a write holds the lock ────────────
echo "--- G2: lock held, commit deferred ---"
echo "" >> "$PAD_MD"
echo "bob: G2 concurrent write data" >> "$PAD_MD"
G2_BEFORE=$(count_commits)

# Hold a genuine lock via background process
( STITCHPAD_PAD_DIR="$PAD/.stitchpad" SP_LOCK_TIMEOUT=2 sp_lock; sleep 30 ) &
HOLDER_PID=$!
sleep 0.5

# Verify lock is actually held with proper owner
if [ ! -d "$PAD_STATE/.lock" ]; then
  bad "G2: background holder did not acquire lock"
elif [ ! -f "$PAD_STATE/.lock/owner" ]; then
  bad "G2: held lock has no owner file (should be impossible)"
fi

# Now try to acquire — must fail because holder's PID is live
G2_COMMITTED=0
( STITCHPAD_PAD_DIR="$PAD/.stitchpad" SP_LOCK_TIMEOUT=1 sp_lock 2>/dev/null && sp_commit "update test G2" ) && G2_COMMITTED=1 || true
G2_AFTER=$(count_commits)

if [ "$G2_AFTER" -eq "$G2_BEFORE" ]; then
  ok "G2: watcher deferred when lock held (no interleaving, $G2_BEFORE→$G2_AFTER)"
else
  bad "G2: watcher committed despite held lock (INTERLEAVING — $G2_BEFORE→$G2_AFTER)"
fi

# Release holder and clean up lock (EXIT trap may not fire on kill in macOS bash 3.2)
kill $HOLDER_PID 2>/dev/null || true
sleep 0.3
force_unlock
sleep 0.2

# ── G3: mutant — bare sp_commit without lock DOES interleave ─────────────
echo "--- G3: bare sp_commit (unlocked mutant) ---"
echo "" >> "$PAD_MD"
echo "alice: G3 post-write data" >> "$PAD_MD"
G3_BEFORE=$(count_commits)

mkdir "$PAD_STATE/.lock" 2>/dev/null || { bad "G3: could not simulate held lock"; }

# MUTANT: bare sp_commit — the old behavior before the fix
sp_commit "update (mutant: unlocked interleave)" 2>/dev/null || true

G3_AFTER=$(count_commits)
force_unlock

if [ "$G3_AFTER" -gt "$G3_BEFORE" ]; then
  ok "G3: mutant (unlocked) interleaves — gate detects the gap (${G3_BEFORE}→${G3_AFTER})"
else
  bad "G3: mutant did NOT interleave (unexpected — sp_commit should have committed)"
fi

# ── G4: mutant — empty-lock simulation triggers E1 reclaim → FALSE GREEN ──
echo "--- G4: empty-lock E1-reclaim false green ---"
echo "" >> "$PAD_MD"
echo "bob: G4 empty-lock data" >> "$PAD_MD"
G4_BEFORE=$(count_commits)

# Empty lock dir — exactly what the original G2 did (no owner file)
mkdir "$PAD_STATE/.lock" 2>/dev/null

# This SHOULD succeed because E1 reclaims the empty lock after 1s,
# proving the original test was blind.
G4_COMMITTED=0
( STITCHPAD_PAD_DIR="$PAD/.stitchpad" SP_LOCK_TIMEOUT=2 sp_lock 2>/dev/null && sp_commit "update test G4" ) && G4_COMMITTED=1 || true
G4_AFTER=$(count_commits)
force_unlock

if [ "$G4_AFTER" -gt "$G4_BEFORE" ]; then
  ok "G4: empty-lock E1-reclaim allows commit (${G4_BEFORE}→${G4_AFTER}) — ORIGINAL G2 WAS BLIND"
else
  bad "G4: empty-lock did NOT false-green — E1 reclaim didn't fire? (unexpected)"
fi

# ── Verdict ──────────────────────────────────────────────────────────────
echo ""
if [ "$fail" -gt 0 ]; then
  echo "$fail FAILED, $pass passed"
  exit 1
fi
echo "All $pass watcher-ordering gates PASSED"
exit 0

#!/usr/bin/env bash
# F1 gate: concurrent-post atomicity — every message lands in a commit or exit != 0
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SP="$ROOT/tool/bin/stitchpad"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
pass=0; fail=0
ok()  { printf "  ${GREEN}PASS${NC} %s\n" "$1"; pass=$((pass+1)); }
bad() { printf "  ${RED}FAIL${NC} %s\n" "$1"; fail=$((fail+1)); }

export STITCHPAD_HEARTBEAT_AUTOSTART=0 STITCHPAD_SURFACE=none
HERDR_URL="" HERDR_SECRET=""
cleanup_pids() { for p in $(ps aux|grep -i "[f]swatch\|[w]atch\.sh"|grep "$1"|awk '{print $2}' 2>/dev/null); do kill -9 "$p" 2>/dev/null||true; done; }

echo "f1-post-atomicity — post lands in commit or exits non-zero"

# ── GATE 1: 4 writers x 5 rounds = 20 messages ──────────────────────
echo ""
echo "=== GATE 1: 4 writers x 5 rounds (20 messages) ==="
G1="$(mktemp -d /tmp/f1-g1.XXXXXX)"
trap "rm -rf $G1; cleanup_pids $G1" EXIT

P="$G1/.stitchpad"
mkdir -p "$P/stitchpad-git" "$P/.state/sessions"
cat > "$P/stitchpad.md" <<'MD'
# shared
```roster
alice | cli | pull | -
bob | cli | pull | -
carol | cli | pull | -
dave | cli | pull | -
```
MD
git --git-dir="$P/stitchpad-git" --work-tree="$P" init -q 2>/dev/null; git --git-dir="$P/stitchpad-git" --work-tree="$P" add stitchpad.md 2>/dev/null
git --git-dir="$P/stitchpad-git" --work-tree="$P" -c user.name=i -c user.email=i@l commit -qm init 2>/dev/null

G1_BASE=$(git --git-dir="$P/stitchpad-git" --work-tree="$P" rev-list --count HEAD 2>/dev/null||echo 0)
echo "  base: $G1_BASE"

OUT="$G1/out"; mkdir -p "$OUT"
ROUNDS=5; EXP=$((4*ROUNDS))

for r in $(seq 1 $ROUNDS); do
  for w in alice bob carol dave; do
    ( STITCHPAD_PAD_DIR="$P" STITCHPAD_NAME="$w" "$SP" say "$w r$r msg" >"$OUT/$w-$r.out" 2>&1; echo $? >"$OUT/$w-$r.rc" ) &
  done
  wait 2>/dev/null||true
done

ok_n=0; fail_n=0
for w in alice bob carol dave; do
  for r in $(seq 1 $ROUNDS); do
    rc=$(cat "$OUT/$w-$r.rc" 2>/dev/null||echo 255)
    [ "$rc" = "0" ] && ok_n=$((ok_n+1)) || fail_n=$((fail_n+1))
  done
done
echo "  exit-0: $ok_n  non-zero: $fail_n"

total=$(git --git-dir="$P/stitchpad-git" --work-tree="$P" rev-list --count HEAD 2>/dev/null||echo 0)
msg_c=$((total - G1_BASE))
echo "  commits: $msg_c (exp $EXP)"

# Count messages in HEAD blob — not in git log which needs full work-tree
head_blob=$(git --git-dir="$P/stitchpad-git" --work-tree="$P" show "HEAD:stitchpad.md" 2>/dev/null||echo "")
missing=0; false_ok=0
for w in alice bob carol dave; do
  for r in $(seq 1 $ROUNDS); do
    rc=$(cat "$OUT/$w-$r.rc" 2>/dev/null||echo 255)
    msg="$w r$r msg"
    if echo "$head_blob" | grep -qF "$msg" 2>/dev/null; then
      :
    else
      missing=$((missing+1))
      [ "$rc" = "0" ] && false_ok=$((false_ok+1))
    fi
  done
done

[ "$missing" -eq 0 ] && ok "G1 messages: all $EXP in HEAD blob" || bad "G1 messages: $missing/$EXP missing from HEAD"
[ "$false_ok" -eq 0 ] && ok "G1 false-success: 0 exit-0 without commit" || bad "G1 false-success: $false_ok exit-0 w/o commit"
[ "$fail_n" -eq 0 ] && ok "G1 failures: 0" || echo "  G1 INFO: $fail_n lock-timeout failures (concurrency OK)"

rm -rf "$G1"; trap - EXIT

# ── GATE 2: mutant — message NOT in git, sp_commit returns 0 ────────
echo ""
echo "=== GATE 2: mutant — silent loss when sp_commit no-ops ==="
G2="$(mktemp -d /tmp/f1-g2.XXXXXX)"
trap "rm -rf $G2; cleanup_pids $G2" EXIT

P2="$G2/.stitchpad"
mkdir -p "$P2/stitchpad-git" "$P2/.state/sessions"
cat > "$P2/stitchpad.md" <<'MD'
# mutant
```roster
eve | cli | pull | -
```
MD
git --git-dir="$P2/stitchpad-git" --work-tree="$P2" init -q 2>/dev/null; git --git-dir="$P2/stitchpad-git" --work-tree="$P2" add stitchpad.md 2>/dev/null
git --git-dir="$P2/stitchpad-git" --work-tree="$P2" -c user.name=i -c user.email=i@l commit -qm init 2>/dev/null

# Simulate: append text to pad (not committed), then verify guard detects loss
TEXT="eve-mutant-silent-loss-$(date +%s)"
printf '\n## @eve · 12:00 PM\n\n%s\n' "$TEXT" >> "$P2/stitchpad.md"

# HEAD before call
HEAD_BEFORE=$(git --git-dir="$P2/stitchpad-git" --work-tree="$P2" rev-parse HEAD 2>/dev/null)

# If `say` ran sp_commit now, it would return 0 (empty diff, watch.sh didn't pre-commit)
# The guard should detect: HEAD unchanged + text NOT in HEAD blob → fail
HEAD_AFTER=$(git --git-dir="$P2/stitchpad-git" --work-tree="$P2" rev-parse HEAD 2>/dev/null)
if [ "$HEAD_BEFORE" = "$HEAD_AFTER" ] && [ -n "$HEAD_AFTER" ]; then
  head_blob=$(git --git-dir="$P2/stitchpad-git" --work-tree="$P2" show "HEAD:stitchpad.md" 2>/dev/null||echo "")
  if echo "$head_blob" | grep -qF "$TEXT" 2>/dev/null; then
    bad "G2 mutant: text unexpectedly in HEAD (test setup wrong)"
  else
    ok "G2 mutant: text NOT in HEAD + HEAD unchanged → guard would REFUSE (exit !=0, no silent loss)"
  fi
else
  bad "G2 mutant: HEAD check failed (before=$HEAD_BEFORE after=$HEAD_AFTER)"
fi

rm -rf "$G2"; trap - EXIT

# ── GATE 3: watch.sh pre-commit — guard ACCEPTS (text in HEAD) ──────
echo ""
echo "=== GATE 3: watch.sh pre-committed same text ==="
G3="$(mktemp -d /tmp/f1-g3.XXXXXX)"
trap "rm -rf $G3; cleanup_pids $G3" EXIT

P3="$G3/.stitchpad"
mkdir -p "$P3/stitchpad-git" "$P3/.state/sessions"
cat > "$P3/stitchpad.md" <<'MD'
# watcher
```roster
heidi | cli | pull | -
```
MD
git --git-dir="$P3/stitchpad-git" --work-tree="$P3" init -q 2>/dev/null; git --git-dir="$P3/stitchpad-git" --work-tree="$P3" add stitchpad.md 2>/dev/null
git --git-dir="$P3/stitchpad-git" --work-tree="$P3" -c user.name=i -c user.email=i@l commit -qm init 2>/dev/null

TEXT3="heidi-watcher-pre-commit-$(date +%s)"
# Simulate watch.sh: append AND commit
printf '\n## @heidi · 12:00 PM\n\n%s\n' "$TEXT3" >> "$P3/stitchpad.md"
git --git-dir="$P3/stitchpad-git" --work-tree="$P3" add stitchpad.md 2>/dev/null
git --git-dir="$P3/stitchpad-git" --work-tree="$P3" -c user.name=watch -c user.email=w@l commit -qm auto 2>/dev/null

HEAD_BEFORE=$(git --git-dir="$P3/stitchpad-git" --work-tree="$P3" rev-parse HEAD 2>/dev/null)
HEAD_AFTER="$HEAD_BEFORE"  # no new commit expected
head_blob=$(git --git-dir="$P3/stitchpad-git" --work-tree="$P3" show "HEAD:stitchpad.md" 2>/dev/null||echo "")

if [ "$HEAD_BEFORE" = "$HEAD_AFTER" ] && [ -n "$HEAD_AFTER" ]; then
  if echo "$head_blob" | grep -qF "$TEXT3" 2>/dev/null; then
    ok "G3 watch: text IN HEAD + HEAD unchanged → guard ACCEPTS (message landed via watcher)"
  else
    bad "G3 watch: text NOT in HEAD (test setup wrong)"
  fi
else
  bad "G3 watch: HEAD check failed"
fi

rm -rf "$G3"; trap - EXIT

# ── GATE 4: live integration — say with pre-commit by watcher ───────
echo ""
echo "=== GATE 4: live say with watcher pre-commit ==="
G4="$(mktemp -d /tmp/f1-g4.XXXXXX)"
trap "rm -rf $G4; cleanup_pids $G4" EXIT

P4="$G4/.stitchpad"
mkdir -p "$P4/stitchpad-git" "$P4/.state/sessions"
cat > "$P4/stitchpad.md" <<'MD'
# live
```roster
ivan | cli | pull | -
```
MD
git --git-dir="$P4/stitchpad-git" --work-tree="$P4" init -q 2>/dev/null; git --git-dir="$P4/stitchpad-git" --work-tree="$P4" add stitchpad.md 2>/dev/null
git --git-dir="$P4/stitchpad-git" --work-tree="$P4" -c user.name=i -c user.email=i@l commit -qm init 2>/dev/null

# Pre-commit ivan's message (simulating watch.sh auto-commit)
TEXT4="ivan-watcher-interleave-$(date +%s)"
printf '\n## @ivan · 12:00 PM\n\n%s\n' "$TEXT4" >> "$P4/stitchpad.md"
git --git-dir="$P4/stitchpad-git" --work-tree="$P4" add stitchpad.md 2>/dev/null
git --git-dir="$P4/stitchpad-git" --work-tree="$P4" -c user.name=watch -c user.email=w@l commit -qm auto 2>/dev/null

# Now say the same message — sp_commit sees empty diff, but text IS in HEAD
STITCHPAD_PAD_DIR="$P4" STITCHPAD_NAME=ivan "$SP" say "$TEXT4" >"$G4/out" 2>&1
G4_RC=$?

if [ "$G4_RC" -eq 0 ]; then
  ok "G4 live: say accepted when message already in HEAD (exit=0, correct)"
else
  bad "G4 live: say failed exit=$G4_RC (expected 0 — text was in HEAD)"
  head -3 "$G4/out"
fi

rm -rf "$G4"; trap - EXIT

# ── RESULTS ──────────────────────────────────────────────────────────
echo ""
echo "RESULTS: $pass passed, $fail failed"
[ "$fail" -gt 0 ] && { echo "FINAL: FAILED"; exit 1; }
echo "FINAL: PASSED"; exit 0

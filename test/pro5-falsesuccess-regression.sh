#!/usr/bin/env bash
# pro5-falsesuccess-regression.sh — prove every command that claims a durable
# effect exits non-zero when the git dir is unwritable (sp_commit cannot succeed).
set -euo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/.."
BIN="$ROOT/tool/bin"
export STITCHPAD_HOME="$ROOT/tool"
export STITCHPAD_HEARTBEAT_AUTOSTART=0
export STITCHPAD_DOCTOR_DISABLE=1

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
pass=0; fail=0

cleanup() { rm -rf "$TMPD" 2>/dev/null || true; pkill -9 -f "fswatch.*$TMPD" 2>/dev/null || true; pkill -9 -f "watch.sh.*$TMPD" 2>/dev/null || true; }
trap cleanup EXIT

TMPD="$(mktemp -d /tmp/pro5-fs2-gate.XXXXXX)"
cd "$TMPD"

# ── fixture: pad with roster + 2 tasks + git history ─────────────────────
PAD=".stitchpad"
mkdir -p "$PAD/.state"
PAD_MD="$PAD/stitchpad.md"
PAD_GIT="$PAD/stitchpad-git"
TS="$(date '+%I:%M %p')"

cat > "$PAD_MD" <<PADEOF
# 🧵 #test-pad — agent stitchpad

\`\`\`roster
alice | human | pull | -
bob   | human | pull | -
\`\`\`

---

## @alice · $TS

msg1

## @alice · $TS

msg2

---

## Tasks

\`\`\`task TASK-1
title: Existing task A
status: todo
priority: none
assignee:
labels:
created: 08-04 00:00
---
A.
\`\`\`

\`\`\`task TASK-2
title: Existing task B
status: todo
priority: none
assignee:
labels:
created: 08-04 00:00
---
B.
\`\`\`
PADEOF

git --git-dir="$PAD_GIT" --work-tree="$PAD" init -q
git --git-dir="$PAD_GIT" --work-tree="$PAD" config user.name stitchpad
git --git-dir="$PAD_GIT" --work-tree="$PAD" config user.email "st@pad.local"
printf '*\n!stitchpad.md\n!tasks.md\n!archive/\n!archive/**\n' > "$PAD_GIT/info/exclude"
git --git-dir="$PAD_GIT" --work-tree="$PAD" add stitchpad.md
git --git-dir="$PAD_GIT" --work-tree="$PAD" commit -q -m "base"
touch "$PAD/tasks.md"
git --git-dir="$PAD_GIT" --work-tree="$PAD" add tasks.md
git --git-dir="$PAD_GIT" --work-tree="$PAD" commit -q -m "init tasks.md"

PAD_DIR="$(cd -P "$PAD" && pwd)"
export PAD_DIR
_pre="$(git --git-dir="$PAD_GIT" --work-tree="$PAD" rev-list --count HEAD 2>/dev/null || echo 0)"

# Roster backup with a new member for restore-roster
_backup="$TMPD/roster.bak"
printf '```roster\nalice | human | pull | -\nbob   | human | pull | -\ncarol | human | pull | -\n```\n' > "$_backup"

# Pad2: NO roster — restore-roster will actually do work.
PAD2="$TMPD/pad2"; mkdir -p "$PAD2/.stitchpad/.state"
P2_MD="$PAD2/.stitchpad/stitchpad.md"; P2_GIT="$PAD2/.stitchpad/stitchpad-git"
cat > "$P2_MD" <<'P2EOF'
# 🧵 #pad2 — agent stitchpad

---

## @alice · 12:00 PM

text
P2EOF
git --git-dir="$P2_GIT" --work-tree="$PAD2/.stitchpad" init -q
git --git-dir="$P2_GIT" --work-tree="$PAD2/.stitchpad" config user.name stitchpad
git --git-dir="$P2_GIT" --work-tree="$PAD2/.stitchpad" config user.email "st@pad.local"
printf '*\n!stitchpad.md\n!tasks.md\n!archive/\n!archive/**\n' > "$P2_GIT/info/exclude"
git --git-dir="$P2_GIT" --work-tree="$PAD2/.stitchpad" add stitchpad.md
git --git-dir="$P2_GIT" --work-tree="$PAD2/.stitchpad" commit -q -m "base"

# Break BOTH
chmod -R a-w "$PAD_GIT"; chmod -R a-w "$P2_GIT"

# ── probes ─────────────────────────────────────────────────────────────────
echo "=== pro5 false-success regression gate ==="
echo ""

probe() {
  local label="$1"; shift
  echo -n "--- [$label] "
  # Run in a subshell so we capture rc without || true swallowing it
  local outfile="$TMPD/probe-$label.out"
  set +e
  "$@" > "$outfile" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "${GREEN}PASS${NC} exit=$rc (honest refusal)"
    (( pass++ ))
  else
    echo "${RED}FAIL${NC} exit=0 (FALSE SUCCESS)"
    echo "  last: $(tail -1 "$outfile")"
    (( fail++ ))
  fi
}

probe "1/6 restore-roster" env PAD_DIR="$PAD2/.stitchpad" "$BIN/stitchpad" restore-roster "$_backup"
probe "2/6 task new"      "$BIN/stitchpad" task new "Probe card"
probe "3/6 task edit"     "$BIN/stitchpad" task edit TASK-2 --priority high
probe "4/6 task move"     "$BIN/stitchpad" task move TASK-1 in_progress
probe "5/6 say"           env STITCHPAD_NAME=alice "$BIN/stitchpad" say "probe message"
probe "6/6 join"          "$BIN/stitchpad" join carol human pull -

# Sanity: no phantom commits
echo ""
_post="$(git --git-dir="$PAD_GIT" --work-tree="$PAD" rev-list --count HEAD 2>/dev/null || echo 0)"
if [ "$_post" = "$_pre" ]; then
  echo "  ${GREEN}PASS${NC} sanity: no phantom commit ($_pre → $_post)"
  (( pass++ ))
else
  echo "  ${RED}FAIL${NC} sanity: commits advanced ($_pre → $_post)"
  (( fail++ ))
fi

echo ""
echo "========== RESULTS =========="
echo "Passed:  $pass"
echo "Failed:  $fail"
[ "$fail" -eq 0 ] || exit 1

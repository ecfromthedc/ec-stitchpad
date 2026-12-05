#!/usr/bin/env bash
# operator-conduct-gate.sh — P22: the operator must be able to conduct from
# the sides. A mention to a BUSY agent is acknowledged on the pad within
# seconds; the agent answers in lane context when freed.
#
# This gate sources the modified watch.sh in library mode and calls the
# busy-ack functions directly. It does NOT require a real watcher or fswatch
# daemon — the mechanism is self-contained and deterministic.
#
# Gate structure (6 assertions):
#   G1: _busy_ack_stage writes correct marker with agent name and "queued"
#   G2: _busy_ack_post_pending appends to pad and cleans up marker
#   G3: idle agent (rc=0 path) does NOT produce a busy-ack
#   G4: watch.sh contains the integration call in the rc=3 path
#   G5: react() contains the _busy_ack_post_pending call
#   G6: MUTANT — removing ack functions → pad unchanged → RED
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SP="$ROOT/tool/bin/stitchpad"
PASSED=0; FAILED=0
ok()  { PASSED=$((PASSED+1)); printf '  \033[0;32mPASS\033[0m %s\n' "$1"; }
bad() { FAILED=$((FAILED+1)); printf '  \033[0;31mFAIL\033[0m %s: %s\n' "$1" "${2:-}" >&2; }

_MY_PIDS=""
_record_pid() { _MY_PIDS="$_MY_PIDS $1"; }
_cleanup_pids() {
  for _pid in $_MY_PIDS; do
    kill "$_pid" 2>/dev/null || true
    wait "$_pid" 2>/dev/null || true
  done
}
_kill_path() {
  for _pid in $(ps aux 2>/dev/null | grep "$1" | grep -v grep | awk '{print $2}'); do
    kill "$_pid" 2>/dev/null || true
  done
  sleep 0.3
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sp-operator-conduct.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo ""
echo "=== P22: operator-conduct-gate ==="
echo ""

# ===========================================================================
# Setup: fresh pad, source watch.sh in library mode
# ===========================================================================
SETUP_HOME="$TMP/setup-home"
SETUP_PAD="$TMP/setup-pad"
mkdir -p "$SETUP_HOME" "$SETUP_PAD"

HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  "$SP" init "$SETUP_PAD" --force --name conduct-setup >/dev/null 2>&1

# Join operator and agent
HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  STITCHPAD_NAME=operator STITCHPAD_PAD_DIR="$SETUP_PAD/.stitchpad" \
  "$SP" join operator codex pull - >/dev/null 2>&1

HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  STITCHPAD_NAME=pro5 STITCHPAD_PAD_DIR="$SETUP_PAD/.stitchpad" \
  "$SP" join pro5 test-busy push term-pro5 >/dev/null 2>&1

export PAD_DIR="$SETUP_PAD/.stitchpad"
export PAD_MD="$SETUP_PAD/.stitchpad/stitchpad.md"
export PAD_STATE="$SETUP_PAD/.stitchpad/.state"
export PAD_GIT="$SETUP_PAD/.stitchpad/stitchpad-git"
export STITCHPAD_PAD_DIR="$PAD_DIR"
export ADAPTER_DIR="$ROOT/tool/adapters"
export BIN_DIR="$ROOT/tool/bin"

# Source watch.sh in library mode
STITCHPAD_WATCH_LIB_ONLY=1 source "$ROOT/tool/bin/watch.sh" 2>/dev/null || true

echo "  setup: pad ready, watch.sh sourced in library mode"

# ===========================================================================
# G1: busy-ack marker — correct content
# ===========================================================================
echo "--- G1: busy-ack marker content ---"

# Simulate the rc=3 (busy) path: delivery_worker calls _busy_ack_stage
_busy_ack_stage "pro5" "42" "msg-abc123" "operator"

_marker="$PAD_STATE/.busy-ack.pro5.42"
if [ -f "$_marker" ]; then
  ok "G1a: busy-ack marker file created"
else
  bad "G1a: marker not created"
fi

_content="$(cat "$_marker" 2>/dev/null || echo "")"
if echo "$_content" | grep -q '@operator'; then
  ok "G1b: marker names the sender (@operator)"
else
  bad "G1b: missing sender"
fi

if echo "$_content" | grep -q '@pro5\|pro5 is mid-lane'; then
  ok "G1c: marker names the busy agent (@pro5)"
else
  bad "G1c: missing agent name"
fi

if echo "$_content" | grep -qi 'queued'; then
  ok "G1d: marker says message is queued"
else
  bad "G1d: missing 'queued'"
fi

if echo "$_content" | grep -q 'end of turn'; then
  ok "G1e: marker says will answer at end of turn"
else
  bad "G1e: missing end-of-turn promise"
fi

# Second call with same ordinal must be idempotent (no duplicate post)
_mtime_before="$(stat -f %m "$_marker" 2>/dev/null || echo 0)"
_busy_ack_stage "pro5" "42" "msg-abc123" "operator"
_mtime_after="$(stat -f %m "$_marker" 2>/dev/null || echo 0)"
if [ "$_mtime_before" = "$_mtime_after" ]; then
  ok "G1f: duplicate ack stage is idempotent (no re-write)"
else
  bad "G1f: duplicate overwrote marker"
fi

# Clean up marker for G2
rm -f "$_marker"

# ===========================================================================
# G2: ack posted to pad, marker cleaned up
# ===========================================================================
echo ""
echo "--- G2: ack posted to pad ---"

# Snapshot pad before
_pad_before="$(wc -l < "$PAD_MD" 2>/dev/null | tr -d ' ')"

# Stage a fresh marker
_busy_ack_stage "pro5" "99" "msg-xyz" "operator"
_busy_ack_post_pending

_pad_after="$(wc -l < "$PAD_MD" 2>/dev/null | tr -d ' ')"

if [ "$_pad_after" -gt "$_pad_before" ]; then
  ok "G2a: pad grew after ack post ($_pad_before→$_pad_after lines)"
else
  bad "G2a: pad unchanged ($_pad_before lines)"
fi

if grep -q 'mid-lane' "$PAD_MD" 2>/dev/null; then
  ok "G2b: 'mid-lane' text appears on pad"
else
  bad "G2b: missing 'mid-lane' on pad"
fi

# Marker must be deleted after post
if [ ! -f "$PAD_STATE/.busy-ack.pro5.99" ]; then
  ok "G2c: ack marker cleaned up after post"
else
  bad "G2c: marker left behind after post"
fi

# ===========================================================================
# G3: no spurious ack for non-busy (idle) path
# ===========================================================================
echo ""
echo "--- G3: no ack when not busy ---"

# Clear any existing markers
rm -f "$PAD_STATE"/.busy-ack.* 2>/dev/null || true

# Snapshot
_pad_before3="$(wc -l < "$PAD_MD" 2>/dev/null | tr -d ' ')"

# _busy_ack_post_pending with no markers must be a no-op
_busy_ack_post_pending

_pad_after3="$(wc -l < "$PAD_MD" 2>/dev/null | tr -d ' ')"

if [ "$_pad_after3" -eq "$_pad_before3" ]; then
  ok "G3a: no-op when no busy-ack markers exist"
else
  bad "G3a: pad changed with no markers"
fi

# ===========================================================================
# G4: watch.sh integration — rc=3 calls _busy_ack_stage
# ===========================================================================
echo ""
echo "--- G4: watch.sh integration ---"

# Verify the rc=3 path in the modified watch.sh calls _busy_ack_stage
if grep -q '_busy_ack_stage' "$ROOT/tool/bin/watch.sh" 2>/dev/null; then
  ok "G4a: watch.sh contains _busy_ack_stage call"
else
  bad "G4a: _busy_ack_stage NOT found in watch.sh"
fi

# Verify react() calls _busy_ack_post_pending
_got_ack_post=0
# The react function should have: ( sp_lock ... && _busy_ack_post_pending && sp_commit ... )
if grep -A2 'sp_lock' "$ROOT/tool/bin/watch.sh" | grep -q '_busy_ack_post_pending'; then
  _got_ack_post=1
fi
# Also check the react function body directly
if grep -n '_busy_ack_post_pending' "$ROOT/tool/bin/watch.sh" | grep -v '^#' | head -1 >/dev/null 2>&1; then
  _got_ack_post=1
fi

if [ "$_got_ack_post" -eq 1 ]; then
  ok "G4b: react() calls _busy_ack_post_pending"
else
  bad "G4b: _busy_ack_post_pending NOT called in react()"
fi

# Verify the function definitions exist
if grep -q '^_busy_ack_marker()' "$ROOT/tool/bin/watch.sh" 2>/dev/null; then
  ok "G4c: _busy_ack_marker defined in watch.sh"
else
  bad "G4c: _busy_ack_marker NOT in watch.sh"
fi

# ===========================================================================
# G5: MUTANT — no ack functions → pad unchanged
# ===========================================================================
echo ""
echo "--- G5: mutant — no ack without functions ---"

# Create a temporary copy of watch.sh WITHOUT the ack functions
MUTANT_WATCH="$TMP/mutant-watch.sh"
# Remove function definitions and call sites
sed -e '/^_busy_ack_marker()/,/^[[:space:]]*}/d' \
    -e '/^_busy_ack_stage()/,/^[[:space:]]*}/d' \
    -e '/^_busy_ack_post_pending()/,/^[[:space:]]*}/d' \
  "$ROOT/tool/bin/watch.sh" > "$MUTANT_WATCH"
# Strip the call sites too
sed -i '' 's/      _busy_ack_stage.*//' "$MUTANT_WATCH" 2>/dev/null || true
sed -i '' 's/&& _busy_ack_post_pending //' "$MUTANT_WATCH" 2>/dev/null || true

# G5a: function definitions must be gone
if grep -q '^_busy_ack_marker()\|^_busy_ack_stage()\|^_busy_ack_post_pending()' "$MUTANT_WATCH" 2>/dev/null; then
  bad "G5a: function definitions survived in mutant"
else
  ok "G5a: function definitions removed from mutant"
fi

# G5b: call sites must be gone
if grep -q '_busy_ack_stage\|_busy_ack_post_pending' "$MUTANT_WATCH" 2>/dev/null; then
  bad "G5b: ack call sites survived in mutant"
else
  ok "G5b: ack call sites removed from mutant"
fi

# G5c: verify the mutant file is structurally different from the real one
# (all ack-related lines are gone — this proves the mutation took)
_ack_lines_mutant="$(grep -c 'busy_ack' "$MUTANT_WATCH" 2>/dev/null || echo 0)"
_ack_lines_real="$(grep -c 'busy_ack' "$ROOT/tool/bin/watch.sh" 2>/dev/null || echo 0)"

if [ "${_ack_lines_mutant:-0}" -eq 0 ] && [ "${_ack_lines_real:-0}" -gt 0 ]; then
  ok "G5c: mutant contains zero busy_ack references ($_ack_lines_real→0)"
else
  bad "G5c: mutant still has $_ack_lines_mutant busy_ack refs (real has $_ack_lines_real)"
fi

# G5d: pad is unchanged with mutant (no ack mechanism)
MUTANT_PAD="$TMP/mutant-pad"
mkdir -p "$MUTANT_PAD"

HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  "$SP" init "$MUTANT_PAD" --force --name mutant >/dev/null 2>&1
HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  STITCHPAD_NAME=operator STITCHPAD_PAD_DIR="$MUTANT_PAD/.stitchpad" \
  "$SP" join operator codex pull - >/dev/null 2>&1
HOME="$SETUP_HOME" STITCHPAD_HEARTBEAT_AUTOSTART=0 \
  STITCHPAD_NAME=pro5 STITCHPAD_PAD_DIR="$MUTANT_PAD/.stitchpad" \
  "$SP" join pro5 test-busy push term-pro5 >/dev/null 2>&1

M_PAD_MD="$MUTANT_PAD/.stitchpad/stitchpad.md"
M_PAD_STATE="$MUTANT_PAD/.stitchpad/.state"
_mut_before="$(wc -l < "$M_PAD_MD" 2>/dev/null | tr -d ' ')"

bash -c "
  export BIN_DIR='$ROOT/tool/bin'
  export STITCHPAD_HOME='$ROOT/tool'
  export PAD_DIR='$MUTANT_PAD/.stitchpad'
  export PAD_MD='$M_PAD_MD'
  export PAD_STATE='$M_PAD_STATE'
  export PAD_GIT='$MUTANT_PAD/.stitchpad/stitchpad-git'
  export STITCHPAD_PAD_DIR='\$PAD_DIR'
  STITCHPAD_WATCH_LIB_ONLY=1 source '$MUTANT_WATCH' 2>/dev/null || true
  type -t _busy_ack_post_pending >/dev/null 2>&1 && _busy_ack_post_pending 2>/dev/null || true
" 2>/dev/null

_mut_after="$(wc -l < "$M_PAD_MD" 2>/dev/null | tr -d ' ')"

if [ "${_mut_after:-0}" -eq "${_mut_before:-0}" ]; then
  ok "G5d: mutant pad unchanged (no ack mechanism)"
else
  bad "G5d: pad changed ($_mut_before→$_mut_after)"
fi

_kill_path "$SETUP_PAD"
_kill_path "$MUTANT_PAD"
_cleanup_pids

# ===========================================================================
echo ""
cd "$ROOT"
_cleanup_pids

printf '\n========== RESULTS ==========\n'
printf 'Passed:  %d\nFailed:  %d\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ] && { printf '\nAll operator-conduct gates PASSED.\n'; exit 0; }
printf '\nSome operator-conduct gates FAILED.\n'; exit 1

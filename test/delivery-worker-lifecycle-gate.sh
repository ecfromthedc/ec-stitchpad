#!/usr/bin/env bash
# delivery-worker-lifecycle-gate.sh — a per-seat delivery worker must END.
#
# THE INCIDENT, 2026-10-02: eight `watch.sh --delivery-worker` processes for
# four DEAD GLM seats were still running on the operator's Mac, up to five days
# after their last delivery. Two per seat (one per watcher generation), all
# orphaned under launchd, each forking a child every few seconds and filling its
# log with "lib.sh: printf: write error: Broken pipe". SIGTERM did nothing; the
# lead needed kill -9. The Mac was at load 158 with 15.7 GB of swap.
#
# Four separate faults, one assertion group each:
#
#   L1  the retry ladder ENDS. An Ocean turn whose daemon cannot report on it
#       used to be polled as "unknown" every 2s forever. It now gives up after
#       the ladder, moves the pending line to a dead-letter file, and the worker
#       exits. Same for a turn stuck "running" past the in-flight cap, and for a
#       seat with no live adapter at all (bounded across worker respawns).
#   L2  ONE worker per seat across watcher generations. A new generation that
#       reads the owner record differently must adopt the live worker, not
#       delete its lock and start a second. A dead owner is replaced. A worker
#       whose lock was taken from it exits on its own.
#   L3  SIGTERM works — even when the worker's launcher ignored TERM and PIPE
#       (bash cannot trap a signal it inherited as ignored). The lock is
#       released and the worker exits without kill -9.
#   L4  no broken-pipe log spam: the task lookup no longer cuts sp_tasks off
#       mid-write.
#   L5  MUTANT: put the old forever-poll back → L1 goes RED.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  \033[0;32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[0;31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sp-lifecycle.XXXXXX")" || { echo "mkdtemp failed" >&2; exit 1; }
# Seat names carry this run's pid, so the process sweeps below can only ever
# match workers this suite started (P9: never a bare pkill).
P="lc$$"
SEATS=""
worker_pids() {  # $1=seat → pids of live workers for exactly that seat
  ps -axo pid=,command= 2>/dev/null \
    | awk -v s="--delivery-worker $1 " 'index($0, s) && $0 !~ /awk/ {print $1}'
}
worker_count() { worker_pids "$1" | wc -l | tr -d ' '; }
cleanup() {
  local _rc=$? s p
  for s in $SEATS; do
    for p in $(worker_pids "$s"); do kill -KILL "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  done
  rm -rf "$TMP" 2>/dev/null || true
  return $_rc
}
trap cleanup EXIT

echo "=== a delivery worker ends, is alone, stops on TERM, and does not spam ==="
echo ""

# ── tool home: a fake curl stands in for the Ocean daemon ─────────────────
# dead.invalid  → connection refused (the daemon for a dead seat)
# live.mock     → serves $MOCK_DAEMON/requests.json
TEST_TOOL="$TMP/tool"; mkdir -p "$TEST_TOOL/adapters" "$TMP/fakebin" "$TMP/daemon"
ln -s "$ROOT/tool/bin" "$TEST_TOOL/bin"
ln -s "$ROOT/tool/adapters/ocean.sh" "$TEST_TOOL/adapters/ocean.sh"
cat > "$TMP/fakebin/curl" <<'CURL'
#!/usr/bin/env bash
url=""; for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
case "$url" in
  *dead.invalid*) exit 7 ;;
  *live.mock*/v1/requests) cat "$MOCK_DAEMON/requests.json" 2>/dev/null || exit 7 ;;
  *) exit 7 ;;
esac
CURL
chmod +x "$TMP/fakebin/curl"
export PATH="$TMP/fakebin:$PATH" MOCK_DAEMON="$TMP/daemon"
printf '{"ok":true,"requests":[{"request_id":"turn-live","state":"running"}]}\n' \
  > "$TMP/daemon/requests.json"
export STITCHPAD_HOME="$TEST_TOOL"
BIN_DIR="$ROOT/tool/bin"
# shellcheck disable=SC1090
source "$ROOT/tool/bin/lib.sh"

new_case() {  # $1=label $2=roster row
  CASE_DIR="$TMP/case-$1"; CASE_PAD="$CASE_DIR/.stitchpad"
  mkdir -p "$CASE_PAD/.state"
  { printf '# lifecycle fixture\n\n```roster\n'; printf '%s\n' "$2"; printf '```\n'; } > "$CASE_PAD/stitchpad.md"
  unset PAD_DIR PAD_MD PAD_GIT PAD_STATE PAD_TASKS PAD_ARCHIVE_DIR
  sp_init_paths "$CASE_PAD" >/dev/null
  export STITCHPAD_PAD_DIR="$PAD_DIR"
}
append_message() { printf '\n## @%s · 00:00\n\n%s\n' "$1" "$2" >> "$PAD_MD"; }
state_value() { sed -n "s/^${2}=//p" "$(delivery_state_file "$1")" 2>/dev/null | tail -1; }
wait_for() {  # $1=tries(0.1s) $2..=command
  local n="$1"; shift
  while [ "$n" -gt 0 ]; do "$@" && return 0; n=$((n - 1)); sleep 0.1; done
  return 1
}
no_worker() { [ ! -d "$(delivery_worker_lock "$1")" ] && [ "$(worker_count "$1")" = 0 ]; }
lock_token() { cat "$(delivery_worker_lock "$1")/token" 2>/dev/null || true; }
lock_pid() { cat "$(delivery_worker_lock "$1")/pid" 2>/dev/null || true; }
# An Ocean delivery that was accepted as daemon turn $2 — the exact shape of
# the 2026-09-27 pending lines (`4|658|m658-...|TASK-329|...|ocean|push|...`).
seed_accepted_turn() {  # $1=seat $2=turn_id
  local meta ord sender mid task
  SEATS="$SEATS $1"
  append_message operator "@$1 please pick up the ladder fix"
  meta="$(sp_current_to_meta "$1" 0)"
  IFS='|' read -r ord sender mid task <<< "$meta"
  printf '1' > "$(delivery_generation_file "$1")"
  printf '1|%s|%s|%s|%s|ocean|push|sess-%s\n' "$ord" "$mid" "${task:--}" "$(delivery_now)" "$1" \
    > "$(delivery_pending_file "$1")"
  printf '%s' "$2" > "$(delivery_turn_file "$1" 1)"
}

new_case bootstrap "${P}boot | ocean | push | t"
STITCHPAD_WATCH_LIB_ONLY=1
# shellcheck disable=SC1090
source "$ROOT/tool/bin/watch.sh"
unset STITCHPAD_WATCH_LIB_ONLY

# Small numbers so the suite runs in seconds; the SHAPE is under test.
export SP_DELIVERY_RETRY_SECONDS=1 SP_DELIVERY_BUSY_RETRY_CAP=1 SP_DELIVERY_BUSY_MAX_ATTEMPTS=3
export SP_DELIVERY_STATUS_UNKNOWN_MAX_SECONDS=2 SP_DELIVERY_POLL_SECONDS=0.5

# ── L1a: a dead seat's accepted turn — status unknown forever ─────────────
new_case dead "${P}ghost | ocean | push | sess"
export OCEAN_DAEMON_URL="http://dead.invalid:9"
seed_accepted_turn "${P}ghost" turn-gone
_line="$(cat "$(delivery_pending_file "${P}ghost")")"
delivery_start_worker "${P}ghost"
if wait_for 150 no_worker "${P}ghost"; then
  ok "L1a the worker for a seat whose daemon is gone EXITED after the ladder"
else
  bad "L1a the worker for a dead seat is still running after 15s (state=$(state_value "${P}ghost" state) code=$(state_value "${P}ghost" error_code))"
fi
[ ! -f "$(delivery_pending_file "${P}ghost")" ] \
  && ok "L1b the pending entry is gone from pending" \
  || bad "L1b the pending entry is still there — the next worker would pick it up again"
if grep -qF "|status_unknown_exhausted|turn-gone|$_line" "$(delivery_dead_letter_file "${P}ghost")" 2>/dev/null; then
  ok "L1c the exact pending line was moved to the dead-letter file, with reason and turn"
else
  bad "L1c dead-letter file missing or wrong: $(cat "$(delivery_dead_letter_file "${P}ghost")" 2>/dev/null)"
fi
[ "$(state_value "${P}ghost" state)" = dead_lettered ] \
  && ok "L1d the delivery shows a named terminal state (dead_lettered), not in_flight" \
  || bad "L1d state is '$(state_value "${P}ghost" state)'"
[ ! -f "$(delivery_turn_file "${P}ghost" 1)" ] \
  && ok "L1e the generation's turn file was cleared with it" \
  || bad "L1e the turn file survived and would keep the seat 'unresolved'"
# The watcher calls delivery_enqueue on every pad event. The retired message
# must stay retired.
delivery_enqueue "${P}ghost" ocean push "sess-${P}ghost"
delivery_enqueue "${P}ghost" ocean push "sess-${P}ghost"
if [ ! -f "$(delivery_pending_file "${P}ghost")" ] && no_worker "${P}ghost"; then
  ok "L1f later pad events do not re-arm the dead-lettered message"
else
  bad "L1f a pad event re-armed the dead-lettered message"
fi

# ── L1g: a turn the daemon reports as running forever ─────────────────────
new_case stuck "${P}stuck | ocean | push | sess"
export OCEAN_DAEMON_URL="http://live.mock:4780"
seed_accepted_turn "${P}stuck" turn-live
SP_DELIVERY_INFLIGHT_MAX_SECONDS=2 delivery_start_worker "${P}stuck"
if wait_for 100 no_worker "${P}stuck" \
   && grep -qF '|inflight_timeout|turn-live|' "$(delivery_dead_letter_file "${P}stuck")" 2>/dev/null; then
  ok "L1g a turn stuck 'running' past the in-flight cap is dead-lettered and the worker exits"
else
  bad "L1g stuck-running turn: worker alive=$(worker_count "${P}stuck") state=$(state_value "${P}stuck" state)"
fi

# ── L1h: a seat with NO live adapter, across worker respawns ──────────────
new_case noadapter "${P}nobody | vanished | push | t"
SEATS="$SEATS ${P}nobody"
append_message operator "@${P}nobody is anyone there"
for _i in 1 2 3 4 5 6; do
  delivery_enqueue "${P}nobody" vanished push t
  wait_for 50 no_worker "${P}nobody" || true
done
_fires="$(grep -c "no adapter 'vanished'" "$PAD_STATE/delivery.${P}nobody.log" 2>/dev/null || echo 0)"
if [ "$_fires" = "$SP_DELIVERY_BUSY_MAX_ATTEMPTS" ] && [ ! -f "$(delivery_pending_file "${P}nobody")" ] \
   && grep -qF '|adapter_exit_2_exhausted|' "$(delivery_dead_letter_file "${P}nobody")" 2>/dev/null; then
  ok "L1h six pad events, $_fires attempts (bound=$SP_DELIVERY_BUSY_MAX_ATTEMPTS), then dead-lettered — no attempt per pad write forever"
else
  bad "L1h no-adapter seat: $_fires attempts for 6 events, pending=$([ -f "$(delivery_pending_file "${P}nobody")" ] && echo yes || echo no)"
fi

# ── L2: exactly one worker per seat across watcher generations ───────────
new_case twin "${P}twin | ocean | push | sess"
export OCEAN_DAEMON_URL="http://live.mock:4780"
seed_accepted_turn "${P}twin" turn-live
delivery_start_worker "${P}twin"
wait_for 50 test "$(state_value "${P}twin" state)" = in_flight || true
_tok1="$(lock_token "${P}twin")"; _pid1="$(lock_pid "${P}twin")"
# A later watcher generation that reads the owner record differently — another
# LANG/TZ for `ps lstart`, or the pad reached through a symlinked path.
_lock="$(delivery_worker_lock "${P}twin")"
IFS='|' read -r _o_pid _o_start _o_tok _o_pad _o_name < "$_lock/owner"
printf '%s|%s|%s|%s|%s\n' "$_o_pid" "ven.  2 oct. 15:29:03 2026" "$_o_tok" "/Users/x/old-path/.stitchpad" "$_o_name" \
  > "$_lock/owner"
delivery_start_worker "${P}twin"
delivery_enqueue "${P}twin" ocean push "sess-${P}twin"
sleep 1
if [ "$(worker_count "${P}twin")" = 1 ] && [ "$(lock_token "${P}twin")" = "$_tok1" ] \
   && kill -0 "$_pid1" 2>/dev/null; then
  ok "L2a a new generation ADOPTED the live worker — still exactly one, same lock"
else
  bad "L2a new generation: $(worker_count "${P}twin") workers, token $_tok1 -> $(lock_token "${P}twin")"
fi
# A dead owner is replaced, by exactly one.
kill -KILL "$_pid1" 2>/dev/null || true
wait "$_pid1" 2>/dev/null || true
wait_for 30 sh -c "! kill -0 $_pid1 2>/dev/null" || true
delivery_start_worker "${P}twin"
delivery_start_worker "${P}twin"
sleep 1
_tok2="$(lock_token "${P}twin")"
if [ "$(worker_count "${P}twin")" = 1 ] && [ -n "$_tok2" ] && [ "$_tok2" != "$_tok1" ]; then
  ok "L2b a dead owner is REPLACED by exactly one new worker"
else
  bad "L2b after the owner died: $(worker_count "${P}twin") workers, token=$_tok2"
fi
# A worker whose lock is taken away (what an older generation's starter did)
# must stop on its own, and must not delete the lock it no longer owns.
_pid2="$(lock_pid "${P}twin")"
rm -rf "$_lock"; mkdir "$_lock"; printf 'foreign' > "$_lock/token"; date +%s > "$_lock/born"
if wait_for 50 sh -c "! kill -0 $_pid2 2>/dev/null"; then
  ok "L2c a worker that lost its lock exits by itself — no orphan keeps running"
else
  bad "L2c a worker kept running after its lock was replaced"
fi
[ "$(lock_token "${P}twin")" = foreign ] \
  && ok "L2d the exiting worker left the new owner's lock alone" \
  || bad "L2d the exiting worker removed a lock it did not own"
rm -rf "$_lock"

# ── L3: SIGTERM, even from a launcher that ignored TERM and PIPE ─────────
new_case term "${P}term | ocean | push | sess"
export OCEAN_DAEMON_URL="http://dead.invalid:9"
seed_accepted_turn "${P}term" turn-gone
( trap '' TERM PIPE; SP_DELIVERY_STATUS_UNKNOWN_MAX_SECONDS=600 delivery_start_worker "${P}term" )
wait_for 50 test -n "$(lock_pid "${P}term")" || true
_tpid="$(lock_pid "${P}term")"
sleep 1
_t0="$(date +%s)"
kill -TERM "$_tpid" 2>/dev/null || true
if wait_for 80 sh -c "! kill -0 $_tpid 2>/dev/null"; then
  ok "L3a SIGTERM stopped the worker in $(( $(date +%s) - _t0 ))s — no kill -9 needed"
else
  bad "L3a the worker ignored SIGTERM for 8s"
  kill -KILL "$_tpid" 2>/dev/null || true
fi
[ ! -d "$(delivery_worker_lock "${P}term")" ] \
  && ok "L3b the TERM handler released the worker lock" \
  || bad "L3b the worker lock was left behind after SIGTERM"
[ -f "$(delivery_pending_file "${P}term")" ] \
  && ok "L3c stopping a worker does not throw away its pending work" \
  || bad "L3c SIGTERM discarded pending work"

# ── L4: no broken-pipe spam from the task lookup ─────────────────────────
new_case pipe "${P}pipe | ocean | push | sess"
{
  printf '```task TASK-1\ntitle: the one we look up\nstatus: doing\nassignee: %s\n---\nfirst\n```\n' "${P}pipe"
  _i=2
  while [ "$_i" -le 1200 ]; do
    printf '```task TASK-%s\ntitle: filler task number %s with a long enough title to fill the pipe\nstatus: todo\n---\nbody text for filler %s\n```\n' "$_i" "$_i" "$_i"
    _i=$((_i + 1))
  done
} >> "$PAD_MD"
_err="$TMP/pipe.err"
( trap '' PIPE; delivery_task_valid "${P}pipe" TASK-1; printf '%s' "$DELIVERY_TASK_STATUS" > "$TMP/pipe.status" ) 2> "$_err"
if ! grep -q 'Broken pipe' "$_err" && [ "$(cat "$TMP/pipe.status" 2>/dev/null)" = doing ]; then
  ok "L4 the task lookup reads a 1200-task pad with SIGPIPE ignored: right answer, no write-error line"
else
  bad "L4 task lookup: status=$(cat "$TMP/pipe.status" 2>/dev/null) stderr=$(head -2 "$_err")"
fi

# ── L5 MUTANT: restore the unbounded unknown poll ─────────────────────────
echo "  -- mutant: unknown-status give-up removed --"
MUT="$TMP/mutant"; mkdir -p "$MUT"; cp -R "$ROOT/tool/." "$MUT/"
python3 - "$MUT/bin/watch.sh" <<'PY'
import sys
p=sys.argv[1]; s=open(p,encoding='utf-8').read()
# Make only the unknown-status give-up unreachable. The in-flight cap (7200s
# by default) still sits behind the `||`, exactly as in production.
old='''          if { [ "$_SR_STREAK" -ge "$busy_max_attempts" ] \\'''
if s.count(old)!=1:
    sys.stderr.write("MUTANT DID NOT APPLY\n"); sys.exit(9)
s=s.replace(old,'''          if false && { [ "$_SR_STREAK" -ge "$busy_max_attempts" ] \\''')
open(p,'w',encoding='utf-8').write(s)
PY
if [ $? -eq 9 ]; then
  bad "L5 MUTANT DID NOT APPLY — INCONCLUSIVE, not a pass"
elif ! bash -n "$MUT/bin/watch.sh" 2>/dev/null; then
  bad "L5 MUTANT does not parse — INCONCLUSIVE, not a pass"
else
  _saved_bin="$BIN_DIR"; BIN_DIR="$MUT/bin"
  new_case mutant "${P}runaway | ocean | push | sess"
  export OCEAN_DAEMON_URL="http://dead.invalid:9"
  seed_accepted_turn "${P}runaway" turn-gone
  delivery_start_worker "${P}runaway"
  sleep 8
  BIN_DIR="$_saved_bin"
  if [ "$(worker_count "${P}runaway")" -ge 1 ] && [ -f "$(delivery_pending_file "${P}runaway")" ]; then
    ok "L5 without the give-up the worker is still polling after 8s — L1a detects it"
  else
    bad "L5 mutant applied but the worker exited anyway — L1a may be testing nothing"
  fi
  for _p in $(worker_pids "${P}runaway"); do kill -KILL "$_p" 2>/dev/null || true; wait "$_p" 2>/dev/null || true; done
fi

echo ""
echo "  passed: $pass  failed: $fail"
[ "$fail" -eq 0 ] || exit 1
echo "LIFECYCLE GREEN — workers end, stay single, stop on TERM, and keep their logs quiet"

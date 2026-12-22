#!/usr/bin/env bash
# seat-keeper.sh — gate for the anti-starvation keeper (v2, mention-oracle).
#
# WHY THIS FILE CHANGED SHAPE: two keeper designs existed in parallel — a
# task-parser one on the hardening branch and this mention-oracle one on the
# live branch. The live one ships, for one decisive reason: production invokes
# `/bin/bash ~/.pasture/bin/seat-keeper.sh` with NO ARGUMENTS every two minutes
# via launchd, and the task-parser keeper answers a bare invocation with a usage
# message and exit 2 — it would have silently switched the fleet's watchdog off.
#
# The previous version of this suite asserted "the keeper source contains no
# wake/peek call" — a grep against the source, standing in for the invariant that
# actually matters: THE KEEPER MUST NOT MOVE A SEAT'S CURSOR. That invariant is
# testable directly, and is stronger than the proxy, because `--peek-ordinal` is
# non-consuming by design and banning it by name forbids a safe read.
#
#   G1  a bare invocation exits 0 (the production path)
#   G2  the conf file is honoured, and a missing conf is not fatal
#   G3  a keeper run does NOT advance any seen.<name> cursor
#   G4  an unreachable daemon FAILS CLOSED WITH A VOICE — no wake, and it says so
#   G5  the quarantine bound exists and is finite
#   G6  no pkill / kill -9 / rm -rf anywhere in the keeper
#   G7  MUTANT: let the keeper consume a mention -> G3 goes RED
#   G9  task wakes that change nothing back off (15 min doubling to 6 h) and never stop for good
#   G10 a session the daemon does not have costs no lookups
#   G11 the mention answer is reused only while the pad and cursor are unchanged
#   G12 a run that is out of time resumes at the next seat
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEEPER="$ROOT/tool/bin/seat-keeper.sh"
export STITCHPAD_HEARTBEAT_AUTOSTART=0

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sk-gate.XXXXXX")" || { echo "mkdtemp failed" >&2; exit 1; }
cleanup() { _rc=$?; rm -rf "$TMP" 2>/dev/null || true; return $_rc; }
trap cleanup EXIT

pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

run_keeper() { # $1=keeper path, rest=env assignments already exported by caller
  ( cd "$TMP" && SEAT_KEEPER_CONF="$TMP/keeper.conf" SEAT_KEEPER_LOG="$TMP/keeper.log" \
      /bin/bash "$1" ) 2>&1
}

echo "=== seat-keeper (v2) ==="
echo ""

# ── G1: the production invocation ───────────────────────────────────
: > "$TMP/keeper.conf"
out="$(run_keeper "$KEEPER")"; rc=$?
if [ "$rc" -eq 0 ]; then ok "G1 bare invocation exits 0 (the launchd path)"
else bad "G1 bare invocation exited $rc — production watchdog would be broken: $(printf '%s' "$out" | head -2)"; fi

# ── G2: conf handling ───────────────────────────────────────────────
printf '%s\n' "$TMP/nosuchrepo" > "$TMP/keeper.conf"
out="$(run_keeper "$KEEPER")"; rc=$?
if [ "$rc" -eq 0 ]; then ok "G2 a conf naming a missing repo is survivable, not fatal"
else bad "G2 keeper exited $rc on a missing repo: $(printf '%s' "$out" | head -2)"; fi

# ── G3: THE INVARIANT — cursors belong to the watcher ───────────────
PAD="$TMP/repo/.stitchpad"; mkdir -p "$PAD/.state"
printf '5' > "$PAD/.state/seen.alpha"
printf '7' > "$PAD/.state/seen.beta"
printf '%s\n' "$TMP/repo" > "$TMP/keeper.conf"
before="$(cat "$PAD/.state/seen.alpha")|$(cat "$PAD/.state/seen.beta")"
run_keeper "$KEEPER" >/dev/null 2>&1
after="$(cat "$PAD/.state/seen.alpha")|$(cat "$PAD/.state/seen.beta")"
if [ "$before" = "$after" ]; then ok "G3 a keeper run left every seen cursor untouched ($after)"
else bad "G3 the keeper MOVED a cursor: $before -> $after"; fi

# ── G4: fail closed, with a voice ───────────────────────────────────
# SEAT_KEEPER_RELOG_S=0 defeats the alert rate limiter. That limiter is correct in
# production — the keeper runs every 120s and must not spam — but its stamp file
# outlives a test run, so without this the alert is emitted once and every later
# run of this gate sees silence and calls it a regression. (It did exactly that.)
out="$( cd "$TMP" && SEAT_KEEPER_CONF="$TMP/keeper.conf" SEAT_KEEPER_LOG="$TMP/k2.log" \
        SEAT_KEEPER_RELOG_S=0 OCEAN_DAEMON_URL="http://127.0.0.1:59999" \
        /bin/bash "$KEEPER" 2>&1 )"
combined="$out$(cat "$TMP/k2.log" 2>/dev/null || true)"
case "$combined" in
  *DAEMON*|*daemon*|*unreachable*) ok "G4 an unreachable daemon is reported, not passed over in silence" ;;
  *) bad "G4 unreachable daemon produced NO voice — the fleet would sit unattended silently" ;;
esac

# ── G4b: a test run must not write into the live install ────────────
# The alert stamp used to be pinned to $HOME/.pasture/ regardless of where the
# log was pointed, so running this very gate suppressed the real fleet's
# daemon-unreachable alert for an hour.
if [ -f "$TMP/.keeper-daemon-unreachable" ]; then
  ok "G4b the alert stamp follows SEAT_KEEPER_LOG — the install is untouched"
else
  bad "G4b no stamp beside the test log; it is being written somewhere else (the install?)"
fi

# ── G5/G6: bounds and blast radius ──────────────────────────────────
if grep -qE '^MAX_STRIKES=[0-9]+' "$KEEPER"; then ok "G5 quarantine bound present ($(grep -oE '^MAX_STRIKES=[0-9]+' "$KEEPER"))"
else bad "G5 no MAX_STRIKES bound — a no-effect wake could repeat forever"; fi
if grep -qE 'pkill|kill -9|kill -KILL|rm -rf' "$KEEPER"; then
  bad "G6 keeper contains pkill/kill -9/rm -rf: $(grep -nE 'pkill|kill -9|kill -KILL|rm -rf' "$KEEPER" | head -1)"
else ok "G6 no pkill, no kill -9, no rm -rf"; fi

# ── G7: MUTANT — a keeper that consumes the mention ─────────────────
echo ""
echo "  -- mutant: keeper consumes the cursor --"
MUT="$TMP/keeper-mutant.sh"; cp "$KEEPER" "$MUT"
python3 - "$MUT" "$PAD/.state" <<'PY'
import sys
p, state = sys.argv[1], sys.argv[2]
s = open(p, encoding='utf-8').read()
anchor = 'echo "=== seat-keeper'
inject = '\nprintf 99 > "%s/seen.alpha" 2>/dev/null || true\n' % state
i = s.index('\n', s.index('set -uo pipefail'))
open(p, 'w', encoding='utf-8').write(s[:i] + inject + s[i:])
PY
if [ $? -ne 0 ]; then
  bad "G7 MUTANT DID NOT APPLY -- INCONCLUSIVE, not a pass"
else
  printf '5' > "$PAD/.state/seen.alpha"
  run_keeper "$MUT" >/dev/null 2>&1
  if [ "$(cat "$PAD/.state/seen.alpha")" != "5" ]; then
    ok "G7 a cursor-consuming keeper is detected by G3"
  else
    bad "G7 mutant applied but G3 would not have caught it"
  fi
fi

# ── G8  the task counter must read where `task new` actually WRITES ──────────
# `stitchpad task new` writes cards to .stitchpad/tasks.md; the pad file keeps
# only a pointer block carrying no status:/assignee:. seat_tasks was handed
# stitchpad.md alone, so it counted 0 for every card created since the tasks.md
# split and the "idle with open tasks" wake could never fire — the watchdog's
# primary job, off in silence. Producer/consumer mismatch, same shape as the
# count.* bug v2 was written to replace.
# The function is extracted rather than sourced: the keeper RUNS on source.
G8DIR="$TMP/g8"; mkdir -p "$G8DIR"
sed -n '/^seat_tasks() {/,/^}/p' "$KEEPER" > "$G8DIR/fn.sh"
if [ ! -s "$G8DIR/fn.sh" ]; then
  bad "G8 could not extract seat_tasks from the keeper"
else
  # A card exactly as `task new --to dale` lands it in tasks.md ...
  cat > "$G8DIR/tasks.md" <<'G8EOF'
```task TASK-1
status: todo
assignee: dale
G8EOF
  printf '```\n' >> "$G8DIR/tasks.md"
  # ... and the pointer block the pad file gets instead: no status, no assignee.
  printf '```task\nsee tasks.md\n```\n' > "$G8DIR/stitchpad.md"

  # shellcheck disable=SC1090
  . "$G8DIR/fn.sh"
  _g8_both="$(seat_tasks dale "$G8DIR/tasks.md" "$G8DIR/stitchpad.md")"
  _g8_padonly="$(seat_tasks dale "$G8DIR/stitchpad.md")"
  _g8_missing="$(seat_tasks dale "$G8DIR/nope.md")"

  [ "$_g8_both" = "1" ] \
    && ok "G8 an open card in tasks.md is counted for its assignee" \
    || bad "G8 open card in tasks.md counted as '$_g8_both', expected 1"

  # This is the mutant, and it must APPLY: reading only the pad file — the exact
  # pre-fix call — has to return 0, or G8 is asserting nothing.
  [ "$_g8_padonly" = "0" ] \
    && ok "G8b MUTANT: reading only the pad file counts 0 — the bug is reproducible" \
    || bad "G8b mutant did not apply: pad-only read returned '$_g8_padonly', expected 0"

  [ "$_g8_missing" = "0" ] \
    && ok "G8c a missing task file counts 0, not empty or an error" \
    || bad "G8c missing task file returned '$_g8_missing', expected 0"
fi

# ── G9-G12  a real run against a fake daemon ────────────────────────────────
# Fake daemon: live-* sessions are idle, busy-* are busy, anything else is a 404. Fake CLI: a roster and a
# mention oracle that counts its calls. Fake heartbeat: accepts every wake and records it.
FD="$TMP/fd"; FP="$FD/repo/.stitchpad"; mkdir -p "$FP/.state" "$FD/state"
cat > "$FD/daemon.py" <<'PY'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        sid = self.path.rstrip('/').split('/')[-1]
        code, body = 200, {"ok": True, "session": {"turns": 1}}
        if sid.startswith('busy-'): body["session"]["active_turn"] = {"id": 1}
        elif sid != 'health' and not sid.startswith('live-'):
            code, body = 404, {"ok": False, "error": "session not found"}
        b = json.dumps(body).encode()
        self.send_response(code); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(sys.argv[1], 'w').write(str(s.server_port)); s.serve_forever()
PY
python3 "$FD/daemon.py" "$FD/port" & FD_PID=$!
trap 'kill "$FD_PID" 2>/dev/null; cleanup' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$FD/port" ] && break; sleep 0.25; done
printf '#!/bin/bash\n[ "$1" = roster ] && { echo "worker|ocean|push|x"; echo "ghost|ocean|push|x"; exit 0; }\n[ "$1" = wake ] && { echo "$2" >> "%s/peeks"; cat "%s/ordinal" 2>/dev/null; }\nexit 0\n' "$FD" "$FD" > "$FD/sp"
printf '#!/bin/bash\necho "$*" >> "%s/wakes"\necho "{\\"ok\\": true}"\n' "$FD" > "$FD/hb"
chmod +x "$FD/sp" "$FD/hb"
echo "$FD/repo" > "$FD/conf"; echo pad > "$FP/stitchpad.md"
printf '```task T1\nstatus: todo\nassignee: worker\n```\n' > "$FP/tasks.md"
printf 'live-1' > "$FP/.state/ocean-session.worker"; printf 'dead-1' > "$FP/.state/ocean-session.ghost"
fake_run() { # $1 = keeper; extra env assignments follow
  local k="$1"; shift
  env HOME="$FD" SEAT_KEEPER_CONF="$FD/conf" SEAT_KEEPER_LOG="$FD/state/keeper.log" SEAT_KEEPER_SP="$FD/sp" \
    OCEAN_HEARTBEAT_BIN="$FD/hb" OCEAN_DAEMON_URL="http://127.0.0.1:$(cat "$FD/port")" "$@" /bin/bash "$k" >/dev/null 2>&1
}
n_of() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }
ago() { echo $(( $(date +%s) - $2 )) > "$FP/.state/keeper-last.$1"; }

fake_run "$KEEPER"
[ "$(n_of "$FD/wakes")" = 1 ] && ok "G9 an idle seat with an open task is woken" || bad "G9 expected 1 wake, got $(n_of "$FD/wakes")"
ago worker 1000; fake_run "$KEEPER"
[ "$(n_of "$FD/wakes")" = 1 ] && ok "G9b no second wake at 1000 s: the first one changed nothing, so the wait doubled" \
  || bad "G9b woke again after 1000 s: $(n_of "$FD/wakes") wakes"
ago worker 1900; fake_run "$KEEPER"
[ "$(n_of "$FD/wakes")" = 2 ] && ok "G9c it is still retried once the longer wait is over" || bad "G9c expected 2 wakes, got $(n_of "$FD/wakes")"
echo "40 1" > "$FP/.state/keeper-tstrike.worker"; ago worker 21700; fake_run "$KEEPER"
[ "$(n_of "$FD/wakes")" = 3 ] && ok "G9d the wait is capped: a seat is never abandoned" || bad "G9d expected 3 wakes, got $(n_of "$FD/wakes")"
printf 'busy-1' > "$FP/.state/ocean-session.worker"; fake_run "$KEEPER"
[ ! -f "$FP/.state/keeper-tstrike.worker" ] && ok "G9e a seat seen working starts again from the short wait" || bad "G9e backoff survived a busy seat"
printf 'live-1' > "$FP/.state/ocean-session.worker"
echo "3 1" > "$FP/.state/keeper-tstrike.worker"; echo 4 > "$FD/ordinal"; echo changed >> "$FP/stitchpad.md"; ago worker 700; fake_run "$KEEPER"
[ "$(n_of "$FD/wakes")" = 4 ] && ok "G9f a new mention is delivered at once, even during task backoff" || bad "G9f mention held back: $(n_of "$FD/wakes") wakes"

if grep -q ghost "$FD/peeks"; then bad "G10 the mention lookup ran for a session that does not exist"
else ok "G10 a dead session gets no mention lookup"; fi
printf 'live-2' > "$FP/.state/ocean-session.ghost"; fake_run "$KEEPER"
grep -q ghost "$FD/peeks" && ok "G10b a rebound seat is picked up on the next run" || bad "G10b rebound seat still treated as dead"

p0="$(n_of "$FD/peeks")"; fake_run "$KEEPER"; p1="$(n_of "$FD/peeks")"
[ "$p1" = "$p0" ] && ok "G11 unchanged pad: the mention answer is reused" || bad "G11 looked up again with nothing changed ($p0 -> $p1)"
echo 4 > "$FP/.state/seen.worker"; fake_run "$KEEPER"; p2="$(n_of "$FD/peeks")"
[ "$p2" -gt "$p1" ] && ok "G11b a moved cursor forces a fresh lookup" || bad "G11b stale answer after the cursor moved"

seen_seats=""
for _ in 1 2 3; do fake_run "$KEEPER" SEAT_KEEPER_BUDGET_S=0; seen_seats="$seen_seats $(cat "$FD/state/.keeper-cursor")"; done
[ "$seen_seats" = " 1 0 1" ] && ok "G12 out of time: the next run carries on from the next seat, then wraps" || bad "G12 cursor went$seen_seats, expected 1 0 1"

echo ""
echo "  passed: $pass  failed: $fail"
[ "$fail" -eq 0 ] || exit 1
echo "seat keeper ok"

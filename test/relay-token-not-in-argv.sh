#!/usr/bin/env bash
# The relay token must never appear on a command line.
#
# The bug: bridge.sh and bridge-push-once.sh built every request as
#   curl -H "authorization: Bearer $TOKEN" ...
# so the token sat in curl's argv, which any local user on the machine can read with `ps`.
# The polling bridge spawns a curl every few seconds, so it was always visible.
#
# Pinned here, with a curl shim first on PATH that logs its argv and the config it is handed:
#   1. bridge-push-once.sh: no curl argv carries the token, and curl still RECEIVES the
#      authorization header (through its -K config), so auth was moved, not dropped
#   2. bridge.sh (the polling loop, a few cycles): the same for every curl it spawns, plus a
#      ps snapshot of the whole process table taken mid-run holds the token nowhere
#   3. a token with a line break is refused, never turned into extra curl config lines
#   4. zero-run guard: the shim must have been called, or the test proves nothing
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SP="$ROOT/tool/bin/stitchpad"
T="$(mktemp -d)"
BRIDGE_PID=""
cleanup() { [ -n "$BRIDGE_PID" ] && kill "$BRIDGE_PID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

TOK="tok-argv-canary-$$-7f3a9c"
mkdir -p "$T/bin" "$T/home" "$T/ws/proj"
cat > "$T/bin/curl" <<'SHIM'
#!/usr/bin/env bash
# Log argv (one call per line) and, for -K, the config contents; answer like an empty relay.
printf '%s\n' "$*" >> "$SHIM_LOG/argv"
prev=""
for a in "$@"; do
  if [ "$prev" = "-K" ] || [ "$prev" = "--config" ]; then cat "$a" >> "$SHIM_LOG/config" 2>/dev/null; fi
  prev="$a"
done
[ -t 0 ] || cat > /dev/null
# stay alive a moment so the ps snapshot in case 2 can see an in-flight curl
[ -n "${SHIM_SLEEP:-}" ] && perl -e 'select(undef,undef,undef,$ENV{SHIM_SLEEP})'
printf '{"messages":[]}'
SHIM
chmod +x "$T/bin/curl"
export SHIM_LOG="$T" PATH="$T/bin:$PATH" HOME="$T/home"
export STITCHPAD_RELAY="http://127.0.0.1:9" STITCHPAD_TOKEN="$TOK"

( cd "$T/ws/proj" && "$SP" init --name proj >/dev/null 2>&1 )
PAD="$T/ws/proj/.stitchpad"

fail=0; np=0; nf=0
pass() { printf "  PASS %s\n" "$1"; np=$((np+1)); }
bad() { printf "  FAIL %s\n" "$1"; nf=$((nf+1)); fail=1; }

echo "=== relay-token-not-in-argv ==="

# 1. one-shot push
: > "$T/argv"; : > "$T/config"
/bin/bash "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" >/dev/null 2>&1
n=$(grep -c . "$T/argv")
[ "$n" -gt 0 ] && pass "push-once called curl ($n)" || bad "push-once never called curl (zero-run)"
grep -qF "$TOK" "$T/argv" && bad "push-once put the token in curl argv" || pass "push-once: token in no curl argv"
grep -qF "authorization: Bearer $TOK" "$T/config" && pass "push-once: curl still gets the auth header via -K" \
  || bad "push-once: curl never received the auth header"

# 2. polling loop: run a few 1 s cycles, snapshot the process table mid-run
: > "$T/argv"; : > "$T/config"
SHIM_SLEEP=0.4 STITCHPAD_BRIDGE_INTERVAL=1 /bin/bash "$ROOT/tool/relay/bridge.sh" "$T/ws" >/dev/null 2>&1 &
BRIDGE_PID=$!
: > "$T/ps"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  perl -e 'select(undef,undef,undef,0.25)'
  ps -Aww -o command= >> "$T/ps" 2>/dev/null
done
kill "$BRIDGE_PID" 2>/dev/null; wait "$BRIDGE_PID" 2>/dev/null; BRIDGE_PID=""
n=$(grep -c . "$T/argv")
[ "$n" -gt 0 ] && pass "bridge loop called curl ($n)" || bad "bridge loop never called curl (zero-run)"
grep -qF "$TOK" "$T/argv" && bad "bridge loop put the token in curl argv" || pass "bridge loop: token in no curl argv"
grep -qF "authorization: Bearer $TOK" "$T/config" && pass "bridge loop: curl still gets the auth header via -K" \
  || bad "bridge loop: curl never received the auth header"
grep -qF "$TOK" "$T/ps" && bad "token visible in a ps snapshot" || pass "token in no process argv (ps snapshot)"

# 3. a line break in the token is refused, not written into the curl config
: > "$T/argv"
STITCHPAD_TOKEN="$TOK"$'\n'"url = http://evil.invalid" /bin/bash "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" >/dev/null 2>&1
rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$T/argv" ] && pass "token with a line break refused (rc=$rc, no curl)" \
  || bad "token with a line break was not refused (rc=$rc)"

echo
echo "Results: $np passed, $nf failed"
exit "$fail"

#!/usr/bin/env bash
# The relay token must never be visible to other processes.
#
# The bug: bridge.sh and bridge-push-once.sh built every request as
#   curl -H "authorization: Bearer $TOKEN" ...
# so the token sat in curl's argv, which any local user on the machine can read with `ps`.
# The polling bridge spawns a curl every few seconds, so it was always visible. The token also
# stayed exported, so every child process inherited it in its environment.
#
# Pinned here, with a curl shim first on PATH that logs its argv, the config it is handed, and
# whether the token is anywhere in its environment:
#   1. bridge-push-once.sh: no curl argv or environment carries the token, and curl still
#      RECEIVES the authorization header (through its -K config): auth was moved, not dropped
#   2. bridge.sh (the polling loop, a few cycles): the same for every curl it spawns, plus a
#      `ps -ww` snapshot of the whole process table taken mid-run holds the token nowhere
#   3. a token with a line break (LF or CR) is refused, never turned into extra curl config lines
#   4. `bash -x` does not print the token
#   5. a REAL curl, against a local perl listener, sends a token with " and \ in it byte-exact,
#      and a ~/.curlrc asking for verbose/trace output never sees the header
#   Zero-run guards: the shim and the listener must have been called, or the test proves nothing.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SP="$ROOT/tool/bin/stitchpad"
T="$(mktemp -d)"
BRIDGE_PID=""; LISTEN_PID=""
cleanup() {
  [ -n "$BRIDGE_PID" ] && kill "$BRIDGE_PID" 2>/dev/null
  [ -n "$LISTEN_PID" ] && kill "$LISTEN_PID" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

TOK="tok-argv-canary-$$-7f3a9c"
printf '%s\n' "$TOK" > "$T/canary"
mkdir -p "$T/bin" "$T/home" "$T/ws/proj"
cat > "$T/bin/curl" <<'SHIM'
#!/usr/bin/env bash
# Log argv (one call per line), the -K config contents, and any environment entry holding the
# canary token; answer like an empty relay.
printf '%s\n' "$*" >> "$SHIM_LOG/argv"
env | grep -F -f "$SHIM_LOG/canary" >> "$SHIM_LOG/envleak" 2>/dev/null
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
REALPATH="$PATH"
export SHIM_LOG="$T" PATH="$T/bin:$PATH" HOME="$T/home" OCEAN_DAEMON_URL="http://127.0.0.1:9"
# TOKEN is exported too: a script that reassigns an inherited exported TOKEN would pass the real
# token to every child under that name
export STITCHPAD_RELAY="http://127.0.0.1:9" STITCHPAD_TOKEN="$TOK" TOKEN="placeholder"

( cd "$T/ws/proj" && "$SP" init --name proj >/dev/null 2>&1 )
PAD="$T/ws/proj/.stitchpad"

fail=0; np=0; nf=0
pass() { printf "  PASS %s\n" "$1"; np=$((np+1)); }
bad() { printf "  FAIL %s\n" "$1"; nf=$((nf+1)); fail=1; }

echo "=== relay-token-not-in-argv ==="

# 1. one-shot push
: > "$T/argv"; : > "$T/config"; : > "$T/envleak"
/bin/bash "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" >/dev/null 2>&1
n=$(grep -c . "$T/argv")
[ "$n" -gt 0 ] && pass "push-once called curl ($n)" || bad "push-once never called curl (zero-run)"
grep -qF "$TOK" "$T/argv" && bad "push-once put the token in curl argv" || pass "push-once: token in no curl argv"
[ -s "$T/envleak" ] && bad "push-once: curl inherited the token in its environment" || pass "push-once: token in no curl environment"
grep -qF "authorization: Bearer $TOK" "$T/config" && pass "push-once: curl still gets the auth header via -K" \
  || bad "push-once: curl never received the auth header"

# 2. polling loop: run a few 1 s cycles, snapshot the process table mid-run
: > "$T/argv"; : > "$T/config"; : > "$T/envleak"; : > "$T/ps"
SHIM_SLEEP=0.4 STITCHPAD_BRIDGE_INTERVAL=1 /bin/bash "$ROOT/tool/relay/bridge.sh" "$T/ws" >/dev/null 2>&1 &
BRIDGE_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  perl -e 'select(undef,undef,undef,0.25)'
  ps -Aww -o command= >> "$T/ps" 2>/dev/null
done
kill "$BRIDGE_PID" 2>/dev/null; wait "$BRIDGE_PID" 2>/dev/null; BRIDGE_PID=""
n=$(grep -c . "$T/argv")
[ "$n" -gt 0 ] && pass "bridge loop called curl ($n)" || bad "bridge loop never called curl (zero-run)"
grep -qF "$TOK" "$T/argv" && bad "bridge loop put the token in curl argv" || pass "bridge loop: token in no curl argv"
[ -s "$T/envleak" ] && bad "bridge loop: curl inherited the token in its environment" || pass "bridge loop: token in no curl environment"
grep -qF "authorization: Bearer $TOK" "$T/config" && pass "bridge loop: curl still gets the auth header via -K" \
  || bad "bridge loop: curl never received the auth header"
grep -qF "$TOK" "$T/ps" && bad "token visible in a ps snapshot" || pass "token in no process argv (ps snapshot)"

# 3. a line break in the token (LF, then CR) is refused, not written into the curl config
for name in LF CR; do
  if [ "$name" = LF ]; then br=$'\n'; else br=$'\r'; fi
  : > "$T/argv"
  STITCHPAD_TOKEN="$TOK${br}url = http://evil.invalid" /bin/bash "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] && [ ! -s "$T/argv" ] && pass "token with $name refused (rc=$rc, no curl)" \
    || bad "token with $name was not refused (rc=$rc)"
done

# 4. an xtrace run does not print the token
/bin/bash -x "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" > /dev/null 2> "$T/xtrace"
if [ ! -s "$T/xtrace" ]; then bad "bash -x produced no trace (zero-run)"
elif grep -qF "$TOK" "$T/xtrace"; then bad "bash -x trace prints the token"
else pass "bash -x trace holds no token"; fi

# 5. real curl, real header bytes: a one-shot perl listener records the request headers
SPECIAL='tok"q\b-'"$$"
: > "$T/req"; rm -f "$T/port"
# a leftover ~/.curlrc with verbose + trace must not get to see the header
printf "verbose\ntrace-ascii = \"%s\"\n" "$T/curltrace" > "$T/home/.curlrc"
perl -MIO::Socket::INET -e '
  my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 5, ReuseAddr => 1) or die "listen: $!";
  open my $p, ">", "$ARGV[0].tmp" or die; print $p $s->sockport, "\n"; close $p; rename "$ARGV[0].tmp", $ARGV[0];
  $SIG{ALRM} = sub { exit 0 }; alarm 20;
  while (my $c = $s->accept) {
    my $h = ""; while (my $l = <$c>) { $h .= $l; last if $l =~ /^\r?\n$/ }
    open my $o, ">>", $ARGV[1]; print $o $h; close $o;
    my $len = ($h =~ /^content-length: *(\d+)/mi) ? $1 : 0; read($c, my $b, $len) if $len;
    print $c "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"messages\":[]}";
    close $c;
  }' "$T/port" "$T/req" &
LISTEN_PID=$!
for _ in $(seq 1 40); do [ -s "$T/port" ] && break; perl -e 'select(undef,undef,undef,0.1)'; done
port=$(cat "$T/port" 2>/dev/null)
PATH="$REALPATH" STITCHPAD_RELAY="http://127.0.0.1:${port:-9}" STITCHPAD_TOKEN="$SPECIAL" \
  /bin/bash "$ROOT/tool/relay/bridge-push-once.sh" "$PAD" >/dev/null 2> "$T/curlerr"
kill "$LISTEN_PID" 2>/dev/null; wait "$LISTEN_PID" 2>/dev/null; LISTEN_PID=""
got=$(tr -d '\r' < "$T/req" | sed -n 's/^[Aa]uthorization: Bearer //p' | head -1)
if [ ! -s "$T/req" ]; then bad "real curl never reached the listener (zero-run)"
elif [ "$got" = "$SPECIAL" ]; then pass "real curl sends a token with \" and \\ byte-exact"
else bad "real curl sent a different token than it was given"; fi
if [ -e "$T/curltrace" ] || grep -qF "$SPECIAL" "$T/curlerr"; then bad "~/.curlrc verbose/trace exposed the header"
else pass "~/.curlrc verbose/trace is ignored (no trace, no header on stderr)"; fi

echo
echo "Results: $np passed, $nf failed"
exit "$fail"

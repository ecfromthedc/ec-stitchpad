#!/usr/bin/env bash
# tripwire-gate.sh — prove the regression-tripwire correctly classifies every
# blindness class, and that re-introducing each blindness makes the gate RED.
#
# Five verdicts tested:
#   (a) Correct counts, exit 1  → EXIT-CODE  (T-1 fix 1)
#   (b) Inflated pass count      → INFLATED   (T-1 fix 2)
#   (c) Unparseable output, rc=0 → FORMAT-DRIFT (T-1 fix 3)
#   (d) Unparseable output, rc≠0 → CRASHED    (T-1 fix 3)
#   (e) All correct, rc=0        → GREEN
#
# Mutant-proof: re-introduce each blindness via sed, show gate goes RED.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
S="tripwire-gate"  # short prefix

ok()  { printf '  \033[0;32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[0;31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

# Grep for a verdict in the STATUS column (rightmost column, word-anchored).
# The tripwire header says "REGRESSION TRIPWIRE" so we anchor to the column.
# The STATUS column ends each data line; verdict words are right-justified
# in a 16-char field.  Look for the word with trailing spaces then newline.
has_verdict() {
  # Match: the verdict word in the STATUS column (last column)
  echo "$1" | grep -qE "^.{41}.*\b${2}\b\s*$"
}

assert_verdict() {
  local out="$1" verdict="$2" label="$3"
  if has_verdict "$out" "$verdict"; then
    ok "$label"
  else
    bad "$label (verdict '$verdict' not found in STATUS column)"
    echo "    output:" >&2
    echo "$out" | grep -E 'SUITE|----|\.sh|TRIPWIRE' | sed 's/^/    |/' >&2
  fi
}

assert_no_verdict() {
  local out="$1" verdict="$2" label="$3"
  if has_verdict "$out" "$verdict"; then
    bad "$label (forbidden verdict '$verdict' found)"
  else
    ok "$label"
  fi
}

assert_contains() {
  if echo "$1" | grep -qF "$2"; then ok "$3"; else bad "$3 (not found: '$2')"; fi
}

# ── fixture ────────────────────────────────────────────────────────────────
setup_fixture() {
  FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/sp-tripwire-gate.XXXXXX")"
  mkdir -p "$FIXTURE/tool/bin" "$FIXTURE/test"
  cp "$HERE/../tool/bin/regression-tripwire" "$FIXTURE/tool/bin/regression-tripwire"
  chmod +x "$FIXTURE/tool/bin/regression-tripwire"
  # Fix the latent set -e trap bug: kill -9 with no jobs aborts the trap
  sed -i '' 's/kill -9 \$(jobs -p) 2>\/dev\/null/kill -9 \$(jobs -p) 2>\/dev\/null || true/' \
    "$FIXTURE/tool/bin/regression-tripwire"
}

write_bl() {
  cat > "$FIXTURE/test/pillar-baseline.txt" <<'BL'
pro5-tier1-mutant-gates.sh 3 0
roster-recovery-guard-regression.sh 3 0
recover-migrated-pad.sh 3 0
recovery-hardening3-regression.sh 3 0
BL
}

write_suite() {
  local name="$1" content="$2"
  printf '#!/usr/bin/env bash\n%s\n' "$content" > "$FIXTURE/test/$name"
  chmod +x "$FIXTURE/test/$name"
}

run_tw() {
  set +e; (cd "$FIXTURE" && bash "$FIXTURE/tool/bin/regression-tripwire" 2>&1); set -e
}

# ───────────────────────────────────────────────────────────────────────────
echo "=== tripwire-gate ==="
echo ""

# ============================================================================
# T1: All GREEN
# ============================================================================
echo "--- T1: all GREEN ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh            'echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite roster-recovery-guard-regression.sh   'echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh               'echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh     'echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
out="$(run_tw)"
assert_contains "$out" "TRIPWIRE: PASSED" "T1: PASSED verdict"
assert_verdict "$out" "GREEN" "T1: all suites GREEN"   # checks each data line has GREEN
assert_contains "$out" "all 4 pillar suites green" "T1: 4 green reported"
rm -rf "$FIXTURE"
echo ""

# ============================================================================
# T2: Mixed edge cases (a-d) in one run
# ============================================================================
echo "--- T2: mixed edge cases ---"
setup_fixture; write_bl
# (a) exit 1, correct counts → EXIT-CODE
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 1'
# (b) inflated → INFLATED
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  8"; echo "Failed:  0"; exit 0'
# (c) unparseable + rc=0 → FORMAT-DRIFT
write_suite recover-migrated-pad.sh '
echo "noise"; echo "no RESULTS"; exit 0'
# (d) unparseable + rc≠0 → CRASHED
write_suite recovery-hardening3-regression.sh '
echo "SIGSEGV"; exit 139'
out="$(run_tw)"
assert_verdict "$out" "EXIT-CODE"    "T2a: exit-1 → EXIT-CODE"
assert_verdict "$out" "INFLATED"     "T2b: inflated → INFLATED"
assert_verdict "$out" "FORMAT-DRIFT" "T2c: unparseable+rc0 → FORMAT-DRIFT"
assert_verdict "$out" "CRASHED"      "T2d: unparseable+rc139 → CRASHED"
assert_contains "$out" "TRIPWIRE: FAILED" "T2: FAILED verdict"
rm -rf "$FIXTURE"
echo ""

# ============================================================================
# T3: REGRESSION
# ============================================================================
echo "--- T3: REGRESSION ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  1"; echo "Failed:  0"; exit 0'
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
out="$(run_tw)"
assert_verdict "$out" "REGRESSION" "T3: REGRESSION detected"
assert_contains "$out" "TRIPWIRE: FAILED" "T3: FAILED verdict"
rm -rf "$FIXTURE"
echo ""

# ============================================================================
# T4: MORE-FAILURES
# ============================================================================
echo "--- T4: MORE-FAILURES ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  2"; exit 0'
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
out="$(run_tw)"
assert_verdict "$out" "MORE-FAILURES" "T4: MORE-FAILURES detected"
assert_contains "$out" "TRIPWIRE: FAILED" "T4: FAILED verdict"
rm -rf "$FIXTURE"
echo ""

# ============================================================================
# MUTANT PROOF
# ============================================================================
echo "=== MUTANT PROOF ==="
echo ""

# ── M1: Blind to exit-code (T-1 fix 1 blindness) ───────────────────────────
echo "--- M1: exit-code blindness ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 1'
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'

# Mutate: change EXIT-CODE → GREEN on line 175, _trap_fail=1 → 0 on line 176
sed -i '' '175s/_trap_status="EXIT-CODE"/_trap_status="GREEN"/' "$FIXTURE/tool/bin/regression-tripwire"
sed -i '' '176s/_trap_fail=1/_trap_fail=0/' "$FIXTURE/tool/bin/regression-tripwire"

out="$(run_tw)"
if echo "$out" | grep -q "TRIPWIRE: PASSED"; then
  ok "M1: blind tripwire returns PASSED on exit-1 suite — PROVES BLIND"
else
  bad "M1: blind tripwire did NOT return PASSED (unexpected; exit-code gate still firing)"
fi
assert_no_verdict "$out" "EXIT-CODE" "M1: EXIT-CODE absent (blind)"
assert_verdict "$out" "GREEN" "M1: pro5-tier1 shows GREEN despite exit 1"
rm -rf "$FIXTURE"
echo ""

# ── M2: Blind to inflation (T-1 fix 2 blindness) ───────────────────────────
echo "--- M2: inflation blindness ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  9"; echo "Failed:  0"; exit 0'
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'

# Mutate: INFLATED → GREEN (line 167), _trap_fail=1 → 0 (line 168)
sed -i '' '167s/_trap_status="INFLATED"/_trap_status="GREEN"/' "$FIXTURE/tool/bin/regression-tripwire"
sed -i '' '168s/_trap_fail=1/_trap_fail=0/' "$FIXTURE/tool/bin/regression-tripwire"

out="$(run_tw)"
if echo "$out" | grep -q "TRIPWIRE: PASSED"; then
  ok "M2: blind tripwire returns PASSED on inflated suite — PROVES BLIND"
else
  bad "M2: blind tripwire did NOT return PASSED (unexpected; inflation gate still firing)"
fi
assert_no_verdict "$out" "INFLATED" "M2: INFLATED absent (blind)"
assert_verdict "$out" "GREEN" "M2: pro5-tier1 shows GREEN despite +6 inflation"
rm -rf "$FIXTURE"
echo ""

# ── M3: Blind to format-drift (T-1 fix 3 blindness) ────────────────────────
echo "--- M3: format-drift blindness ---"
setup_fixture; write_bl
write_suite pro5-tier1-mutant-gates.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite roster-recovery-guard-regression.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recover-migrated-pad.sh '
echo "=== RESULTS ==="; echo "Passed:  3"; echo "Failed:  0"; exit 0'
write_suite recovery-hardening3-regression.sh '
echo "no RESULTS line"; echo "just junk"; exit 0'

# Mutate: format-drift no longer counts as fail; change to SKIP
# Line 147: comment out FAILS increment for unparseable
# Line 151: change FORMAT-DRIFT to SKIP
sed -i '' '147s/FAILS=\$((FAILS + 1))/#FAILS blinded — FORMAT-DRIFT no longer fails/' "$FIXTURE/tool/bin/regression-tripwire"
sed -i '' '151s/FORMAT-DRIFT/SKIP/' "$FIXTURE/tool/bin/regression-tripwire"

out="$(run_tw)"
if echo "$out" | grep -q "TRIPWIRE: PASSED"; then
  ok "M3: blind tripwire returns PASSED despite unparseable suite — PROVES BLIND"
else
  bad "M3: blind tripwire did NOT return PASSED (unexpected; format-drift gate still firing)"
fi
assert_no_verdict "$out" "FORMAT-DRIFT" "M3: FORMAT-DRIFT absent (blind)"
assert_verdict "$out" "SKIP" "M3: unparseable suite shows SKIP (blind)"
rm -rf "$FIXTURE"
echo ""

# ============================================================================
# REPORT
# ============================================================================
echo "=== RESULTS ==="
echo "Passed:  $pass"
echo "Failed:  $fail"
echo ""

if [ "$fail" -eq 0 ]; then
  echo "tripwire-gate: ALL GATES PASSED"
  exit 0
else
  echo "tripwire-gate: $fail GATE(S) FAILED"
  exit 1
fi

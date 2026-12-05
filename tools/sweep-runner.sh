#!/usr/bin/env bash
# pro5 serial sweep runner for candidate v13 (c5ac008)
# Runs every test/*.sh serially, records metrics, re-runs failures.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
export STITCHPAD_HOME="$ROOT"
unset HERDR_ HERDR_SURFACE HERDR_SESSION_ID HERDR_TOKEN HERDR_API
unset STITCHPAD_STEAL STITCHPAD_NAME STITCHPAD_PAD_DIR STITCHPAD_SESSION
export STITCHPAD_HEARTBEAT_AUTOSTART=0
export SP_RECOVERY_MAX_ATTEMPTS=3
export SP_RECOVERY_BUDGET_SECONDS=120

TMPDIR_BASE="${TMPDIR:-/tmp}"
OUTFILE="/tmp/pro5-sweep-v13-results.txt"
LOG_DIR="/tmp/pro5-sweep-v13-logs"
mkdir -p "$LOG_DIR"

> "$OUTFILE"
echo "# pro5 serial sweep — candidate v13 (c5ac008) — $(date)" | tee -a "$OUTFILE"
echo "# format: suite | exit | passed | failed | duration_s | leaked_procs | leaked_tmpdirs | run# | note" | tee -a "$OUTFILE"
echo "" | tee -a "$OUTFILE"

TIMEOUT=180  # seconds per test

run_suite() {
  local suite="$1" run_num="$2"
  local name="$(basename "$suite")"
  local log="$LOG_DIR/${name}.run${run_num}.log"
  
  # Count baseline leaked processes (fswatch/watch.sh NOT in our tmpdir)
  local procs_before
  procs_before=$(ps aux | grep -cE 'fswatch|watch\.sh' 2>/dev/null || echo 0)
  
  local tmpdirs_before
  tmpdirs_before=$(ls -1d "$TMPDIR_BASE"/sp-* "$TMPDIR_BASE"/sp-h3-* "$TMPDIR_BASE"/sp-run.* 2>/dev/null | wc -l | tr -d ' ')
  [ -z "$tmpdirs_before" ] && tmpdirs_before=0
  
  echo "  [$run_num] $name ..."
  
  local start_time end_time
  start_time=$(date +%s)
  local rc=0
  timeout "$TIMEOUT" bash "$suite" > "$log" 2>&1 || rc=$?
  end_time=$(date +%s)
  local duration=$((end_time - start_time))
  
  if [ $rc -eq 124 ]; then
    echo "    TIMEOUT (${TIMEOUT}s)"
    echo "$name | 124 | - | - | $duration | - | - | $run_num | TIMEOUT" >> "$OUTFILE"
    return 124
  fi
  
  # Parse passed/failed from log
  local passed=0 failed=0
  if passed=$(grep -cE '^\s*(✓|PASS|ok\b|PASS\b)' "$log" 2>/dev/null) || passed=0; then :; fi
  if failed=$(grep -cE '^\s*(✗|FAIL|FAILED|bad\b)' "$log" 2>/dev/null) || failed=0; then :; fi
  
  # Also check for "Passed:" / "Failed:" summary lines
  local sum_pass sum_fail
  sum_pass=$(grep -oE 'Passed:\s+[0-9]+' "$log" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo "")
  sum_fail=$(grep -oE 'Failed:\s+[0-9]+' "$log" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo "")
  [ -n "$sum_pass" ] && passed="$sum_pass"
  [ -n "$sum_fail" ] && failed="$sum_fail"
  
  # Also try "===" RESULTS ===" format
  local res_pass res_fail
  res_pass=$(grep -oE '([0-9]+) PASS' "$log" 2>/dev/null | head -1 | grep -oE '[0-9]+' || echo "")
  res_fail=$(grep -oE '([0-9]+) FAIL' "$log" 2>/dev/null | head -1 | grep -oE '[0-9]+' || echo "")
  [ -n "$res_pass" ] && passed="$res_pass"
  [ -n "$res_fail" ] && failed="$res_fail"
  
  # Leaked processes
  sleep 0.5
  local procs_after
  procs_after=$(ps aux | grep -cE 'fswatch|watch\.sh' 2>/dev/null || echo 0)
  local leaked_procs=$((procs_after - procs_before))
  [ $leaked_procs -lt 0 ] && leaked_procs=0
  
  # Leaked tmpdirs
  local tmpdirs_after
  tmpdirs_after=$(ls -1d "$TMPDIR_BASE"/sp-* "$TMPDIR_BASE"/sp-h3-* "$TMPDIR_BASE"/sp-run.* 2>/dev/null | wc -l | tr -d ' ')
  [ -z "$tmpdirs_after" ] && tmpdirs_after=0
  local leaked_tmpdirs=$((tmpdirs_after - tmpdirs_before))
  [ $leaked_tmpdirs -lt 0 ] && leaked_tmpdirs=0
  
  echo "$name | $rc | $passed | $failed | $duration | $leaked_procs | $leaked_tmpdirs | $run_num |" >> "$OUTFILE"
  
  local verdict="PASS"
  [ "$failed" != "0" ] && verdict="FAIL"
  [ "$rc" != "0" ] && verdict="FAIL"
  echo "    $verdict (rc=$rc, ${passed}P/${failed}F, ${duration}s, leak_p=$leaked_procs leak_d=$leaked_tmpdirs)"
  
  return $rc
}

# Get all test files sorted
TESTS=($(ls test/*.sh | sort))
SKIP=("test/test-runner.sh")
FILTERED=()
for t in "${TESTS[@]}"; do
  skip=0
  for s in "${SKIP[@]}"; do
    [ "$t" = "$s" ] && skip=1 && break
  done
  [ $skip -eq 0 ] && FILTERED+=("$t")
done

echo "=== Running ${#FILTERED[@]} test files (serially) ==="

# PASS 1: run every test
declare -A FAILED_TESTS
for suite in "${FILTERED[@]}"; do
  run_suite "$suite" 1 || true
  # Mark for re-run if failure detected
  local name="$(basename "$suite")"
  local line
  line=$(grep "^$name |" "$OUTFILE" 2>/dev/null | tail -1)
  if echo "$line" | grep -qE '\| [1-9][0-9]* \|.*\| 1 \|'; then
    # Has failures (non-zero in column 3)
    FAILED_TESTS["$suite"]=1
  elif echo "$line" | grep -q 'TIMEOUT'; then
    FAILED_TESTS["$suite"]=1
  fi
  # Also re-run if exit code non-zero
  local exit_code=$(echo "$line" | awk -F'|' '{gsub(/ /,""); print $2}')
  if [ "$exit_code" != "0" ] && [ "$exit_code" != "" ]; then
    FAILED_TESTS["$suite"]=1
  fi
done

echo ""
echo "=== PASS 1 complete. Re-running ${#FAILED_TESTS[@]} failures ==="

# PASS 2: re-run failures
for suite in "${!FAILED_TESTS[@]}"; do
  echo "  --- re-run ---"
  run_suite "$suite" 2 || true
done

echo ""
echo "=== SWEEP COMPLETE ==="
echo "Results: $OUTFILE"
echo "Logs: $LOG_DIR"

# Print summary
echo ""
echo "=== SUMMARY ==="
awk -F'|' 'NR>3 && $8 ~ /1/ {
  name=$1; gsub(/ /,"",name);
  rc=$2; gsub(/ /,"",rc);
  pass=$3; gsub(/ /,"",pass);
  fail=$4; gsub(/ /,"",fail);
  dur=$5; gsub(/ /,"",dur);
  leak_p=$6; gsub(/ /,"",leak_p);
  leak_d=$7; gsub(/ /,"",leak_d);
  note=$9;
  verdict="PASS";
  if(rc!=0) verdict="FAIL(rc="rc")";
  if(fail+0 > 0) verdict="FAIL";
  printf "%-45s | rc=%-3s | %3sP/%2sF | %4ss | leak_p=%-2s leak_d=%-2s | %s\n", name, rc, pass, fail, dur, leak_p, leak_d, verdict
}' "$OUTFILE"

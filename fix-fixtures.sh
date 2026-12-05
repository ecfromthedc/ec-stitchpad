#!/usr/bin/env bash
# Apply fixture fixes to test suites
set -euo pipefail
cd /Users/ecfromthedc/dev/agents/stitchpad-wt/pro2-triage

# Fix function for each file
fix_tmpdir_steal() {
  local f="$1"
  # Add _tdir fix after set -euo pipefail
  perl -i -pe '
    if ($. == 2 && /^set -euo pipefail/) { $_ .= "_tdir=\"\${TMPDIR:-/tmp}\"; _tdir=\"\${_tdir%/}\"\n"; }
    s/\$\{TMPDIR:-\/tmp\}\//\$\{_tdir\}\//g
  ' "$f"
  # Add STITCHPAD_STEAL=1 after HEARTBEAT export if not present
  if ! grep -q "STITCHPAD_STEAL" "$f"; then
    perl -i -pe 's/^(export STITCHPAD_HEARTBEAT_AUTOSTART=0)$/$&\nexport STITCHPAD_STEAL=1/' "$f"
  fi
}

for f in test/reset-recovery.sh test/rc1-c11-c13-regression.sh test/phaseb-hardening-regression.sh test/phaseb-hardening2-regression.sh; do
  echo "Patching: $f"
  fix_tmpdir_steal "$f"
done

# wake-regression already has STITCHPAD_STEAL=1
echo "Patching: test/wake-regression.sh"
perl -i -pe '
  if ($. == 2 && /^set -euo pipefail/) { $_ .= "_tdir=\"\${TMPDIR:-/tmp}\"; _tdir=\"\${_tdir%/}\"\n"; }
  s/\$\{TMPDIR:-\/tmp\}\//\$\{_tdir\}\//g
' test/wake-regression.sh

# empty-lock-reclaim uses set -uo pipefail
echo "Patching: test/empty-lock-reclaim-gate.sh"
perl -i -pe '
  if ($. == 2 && /^set -uo pipefail/) { $_ .= "_tdir=\"\${TMPDIR:-/tmp}\"; _tdir=\"\${_tdir%/}\"\n"; }
  s/\$\{TMPDIR:-\/tmp\}\//\$\{_tdir\}\//g
' test/empty-lock-reclaim-gate.sh
if ! grep -q "STITCHPAD_STEAL" test/empty-lock-reclaim-gate.sh; then
  perl -i -pe 's/^(STITCHPAD_HEARTBEAT_AUTOSTART=0) /$& STITCHPAD_STEAL=1 /' test/empty-lock-reclaim-gate.sh
fi

echo "All patched"
# Verify
for f in test/reset-recovery.sh test/wake-regression.sh test/empty-lock-reclaim-gate.sh test/phaseb-hardening-regression.sh test/phaseb-hardening2-regression.sh test/rc1-c11-c13-regression.sh; do
  echo "--- $f ---"
  head -5 "$f"
  grep -c "STITCHPAD_STEAL" "$f"
done
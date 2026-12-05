#!/usr/bin/env python3
"""pro5 serial sweep runner for candidate v13 (c5ac008)"""
import subprocess, os, time, glob, sys

ROOT = os.getcwd()
os.environ['STITCHPAD_HOME'] = ROOT
for v in ['HERDR_', 'HERDR_SURFACE', 'HERDR_SESSION_ID', 'HERDR_TOKEN', 'HERDR_API',
          'STITCHPAD_STEAL', 'STITCHPAD_NAME', 'STITCHPAD_PAD_DIR', 'STITCHPAD_SESSION',
          'CLAUDE_CODE_SESSION_ID', 'CODEX_SESSION_ID']:
    os.environ.pop(v, None)
os.environ['STITCHPAD_HEARTBEAT_AUTOSTART'] = '0'
os.environ['SP_RECOVERY_MAX_ATTEMPTS'] = '3'
os.environ['SP_RECOVERY_BUDGET_SECONDS'] = '120'

def count_procs():
    try:
        r = subprocess.run("ps aux | grep -cE 'fswatch|watch\\.sh'", shell=True, capture_output=True, text=True, timeout=5)
        return int(r.stdout.strip() or 0)
    except: return 0

def count_tmpdirs():
    try:
        r = subprocess.run("ls -1d /tmp/sp-* /tmp/sp-h3-* /tmp/sp-run.* 2>/dev/null | wc -l", shell=True, capture_output=True, text=True, timeout=5)
        return int(r.stdout.strip() or 0)
    except: return 0

def parse_log(logfile):
    """Parse a test log file to extract passed/failed counts."""
    try:
        with open(logfile) as f:
            text = f.read()
    except: return ("?","0")
    
    passed = ""
    failed = ""
    
    # Pattern 1: "Passed:  N" / "Failed:  M"
    import re
    m = re.search(r'Passed:\s+(\d+)', text)
    if m: passed = m.group(1)
    m = re.search(r'Failed:\s+(\d+)', text)
    if m: failed = m.group(1)
    
    # Pattern 2: "N PASS" / "M FAIL" (RESULTS line)
    if not passed:
        m = re.search(r'(\d+)\s+PASS', text)
        if m: passed = m.group(1)
    if not failed:
        m = re.search(r'(\d+)\s+FAIL', text)
        if m: failed = m.group(1)
    
    # Pattern 3: Count PASS/FAIL markers
    if not passed:
        c = text.count('PASS')
        if c > 0: passed = str(c)
    if not failed:
        c = text.count('FAIL')
        if c > 0 and 'Some' not in text[max(0, text.rfind('FAIL')-20):text.rfind('FAIL')+20]:
            failed = str(c)
    
    return (passed or "?", failed or "0")

test_files = sorted(glob.glob("test/*.sh"))
test_files = [t for t in test_files if not t.endswith('/test-runner.sh')]

print(f"=== Serial sweep: {len(test_files)} tests on v13 (c5ac008) ===\n")

results = []
for i, suite in enumerate(test_files):
    name = os.path.basename(suite)
    logfile = f"/tmp/v13-{name}.log"
    
    p_before = count_procs()
    d_before = count_tmpdirs()
    
    t0 = time.time()
    try:
        r = subprocess.run(["bash", suite], capture_output=True, text=True, timeout=180, cwd=ROOT)
        rc = r.returncode
        with open(logfile, 'w') as f:
            f.write(r.stdout)
            f.write(r.stderr)
    except subprocess.TimeoutExpired:
        rc = 124
        with open(logfile, 'w') as f:
            f.write("TIMEOUT after 180s\n")
    except Exception as e:
        rc = 255
        with open(logfile, 'w') as f:
            f.write(f"RUNNER ERROR: {e}\n")
    
    dur = round(time.time() - t0)
    time.sleep(0.3)
    
    passed, failed = parse_log(logfile)
    
    p_after = count_procs()
    d_after = count_tmpdirs()
    leak_p = max(0, p_after - p_before)
    leak_d = max(0, d_after - d_before)
    
    # verdict
    verdict = "OK"
    if rc not in (0, 1) and passed == "?":
        verdict = "ERR"
    elif failed not in ("0", ""):
        verdict = "FAIL"
    
    results.append((name, rc, passed, failed, dur, leak_p, leak_d, verdict))
    print(f"  {name:<45} rc={rc:<3} {passed:>3}P/{failed:>2}F {dur:>4}s Lp={leak_p:<2} Ld={leak_d:<2} {verdict}")
    sys.stdout.flush()

# Write CSV
with open('/tmp/pro5-sweep-v13.csv', 'w') as f:
    f.write("suite,rc,passed,failed,duration_s,leak_p,leak_d,verdict\n")
    for r in results:
        f.write(f"{r[0]},{r[1]},{r[2]},{r[3]},{r[4]},{r[5]},{r[6]},{r[7]}\n")

# Summary
failures = [r for r in results if r[7] != "OK"]
print(f"\n=== PASS 1 DONE: {len(failures)} failures ===")

# Re-run failures
if failures:
    print(f"\n=== PASS 2: re-run {len(failures)} failures ===")
    for name, _, _, _, _, _, _, _ in failures:
        suite_path = f"test/{name}"
        logfile = f"/tmp/v13-{name}.run2.log"
        t0 = time.time()
        try:
            r = subprocess.run(["bash", suite_path], capture_output=True, text=True, timeout=180, cwd=ROOT)
            rc = r.returncode
            with open(logfile, 'w') as f:
                f.write(r.stdout); f.write(r.stderr)
        except subprocess.TimeoutExpired:
            rc = 124
        except:
            rc = 255
        dur = round(time.time() - t0)
        passed, failed = parse_log(logfile)
        print(f"  {name:<45} rc={rc:<3} {passed:>3}P/{failed:>2}F {dur:>4}s [re-run]")

print("\n=== SWEEP COMPLETE ===")
print(f"\nResults: /tmp/pro5-sweep-v13.csv")

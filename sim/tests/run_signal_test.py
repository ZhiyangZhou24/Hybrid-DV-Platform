#!/usr/bin/env python3
"""Run tests/signal_simv + tests/signal_mock with isolated shm; emit PASS/FAIL."""
import os, subprocess, sys, tempfile, time
from pathlib import Path
HERE = Path(__file__).resolve().parent
SIM = HERE.parent
shm = f"/dev/shm/vcore_sig_test_{os.getpid()}_{time.time_ns()}"
tmp = Path(tempfile.mkdtemp(prefix="vcore_sig_"))
simv_log = tmp / "simv.log"
mock_log = tmp / "mock.log"
for f in (shm,):
    try: os.unlink(f)
    except FileNotFoundError: pass
with open(simv_log, "w") as so:
    simv = subprocess.Popen(
        [os.environ.get("SIGNAL_SIMV", str(SIM / "signal_simv")), "+UVM_TESTNAME=signal_bridge_test",
         f"+DPI_SHM={shm}"],
        cwd=str(SIM), stdout=so, stderr=subprocess.STDOUT)
with open(mock_log, "w") as mo:
    mock = subprocess.Popen(
        [str(HERE / "signal_mock"), "--shm", shm],
        cwd=str(SIM), stdout=mo, stderr=subprocess.STDOUT)
ok = True
try:
    rs = simv.wait(timeout=30)
except subprocess.TimeoutExpired:
    simv.kill(); simv.wait(); rs = -9; ok = False
try:
    rm = mock.wait(timeout=30)
except subprocess.TimeoutExpired:
    mock.kill(); mock.wait(); rm = -9; ok = False
txt = simv_log.read_text(errors="replace")
mtxt = mock_log.read_text(errors="replace")
if rs != 0 or rm != 0:
    ok = False
if "SIGNAL_IF_TEST: PASS" not in txt:
    ok = False
if "UVM_ERROR :    0" not in txt:
    ok = False
if "SIGNAL_MOCK_OK" not in mtxt:
    ok = False
try: os.unlink(shm)
except FileNotFoundError: pass
if not ok:
    print(txt[-1200:])
    print("--- mock ---")
    print(mtxt[-500:])
    print(f"keep logs: {tmp}")
else:
    print("SIGNAL SMOKE: PASS")
    import shutil; shutil.rmtree(tmp, ignore_errors=True)
sys.exit(0 if ok else 1)

"""P0-D single-core timing acceptance. Run from sim with make quantum-timing."""
import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

SIM = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SIM))
from smoke_checks import check_simv_exit
from time_observe import check_time_report, parse_time

QEMU = os.environ.get("QEMU_BIN", SIM.parents[1] / "qemu/build/qemu-system-aarch64")
SIMV = os.environ.get("VCORE_SIMV", SIM / "simv")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def launch(path, cmd, env):
    with path.open("w") as f:
        return subprocess.Popen(cmd, cwd=SIM, stdout=f, stderr=subprocess.STDOUT, env=env)


def stop(proc):
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def wait_marker(proc, path, marker, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if path.exists() and marker in path.read_text(errors="replace"):
            return
        if proc.poll() is not None:
            break
        time.sleep(.002)
    raise RuntimeError(f"missing {marker} in {path}")


def run(folder, case, q):
    folder.mkdir(parents=True)
    shm = folder / "bridge"
    uart, sv, cpu = (folder / name for name in ("uart", "sv.log", "cpu.log"))
    env = dict(os.environ, VCORE_TIMING_TRACE="1")
    sim = launch(sv, ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=m2_smoke_test",
                      "+VCORE_TIMING", f"+DPI_SHM={shm}"], env)
    guest = None
    try:
        wait_marker(sim, sv, "bridge ready", 20)
        cmd = [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
               "-m", "256", "-display", "none", "-monitor", "none", "-serial", f"file:{uart}",
               "-kernel", f"guest/{case}.elf", "-global", f"axi-proxy.shm-path={shm}",
               "-accel", "tcg,thread=single", "-icount", "shift=3,sleep=off"]
        if q:
            cmd += ["-global", "axi-proxy.sync-mode=quantum",
                    "-global", f"axi-proxy.sync-quantum-ns={q}"]
        if case == "timing":
            cmd += ["-global", "axi-proxy.irq-edge=on"]
        start = time.monotonic()
        guest = launch(cpu, cmd, env)
        wait_marker(guest, uart, "TIMING PASS", 45)
        elapsed = time.monotonic() - start
        sim.wait(timeout=10)
    finally:
        stop(guest)
        stop(sim)
        shm.unlink(missing_ok=True)
    log = sv.read_text(errors="replace")
    require(*check_simv_exit(log, sim.returncode, True))
    require(guest.returncode == 0, f"QEMU exit {guest.returncode}")
    require(*check_time_report(cpu, log, require_irq=case == "timing", quantum_ns=q))
    row = dict(case=case, quantum_ns=q, seconds=elapsed)
    if q:
        row["report"] = parse_time(next(line for line in cpu.read_text().splitlines()
                                        if line.startswith("VCORE_TIME ")))
    if case == "interval":
        check_interval(log, row)
    else:
        check_driver(log, uart.read_text(), row)
    return row


def check_interval(log, row):
    def pairs(side):
        matches = re.findall(rf"TIMING_{side} id=(\d+) ns=(\d+)", log)
        require([int(i) for i, _ in matches] == list(range(256)), f"{side} order/count")
        ns = [int(t) for _, t in matches]
        return [b-a for a, b in zip(ns[::2], ns[1::2])]
    q = row["quantum_ns"]
    require("VCORE_FINISH code=0 txns=258 " in log, "wrong workload")
    if q:
        cpu = pairs("CPU")
        require(set(cpu) == {1000}, f"unexpected CPU intervals {set(cpu)}")
    gaps = pairs("DUT")
    require(min(gaps) > 0, "non-positive DUT interval")
    errors = [abs(g-1000) for g in gaps]
    if q:
        require(max(errors) <= 2*q, "interval outside double endpoint error bound")
        row.update(mean_abs_error_ns=statistics.mean(errors), max_abs_error_ns=max(errors))
    row.update(dut_ns=gaps)


def check_driver(log, uart, row):
    for msg in ("POLL ready=1 timeout=1", "WATCHDOG count=1", "BURST count=2"):
        require(uart.count("TIMING_" + msg) == 1, msg)
    feeds = [int(x) for x in re.findall(r"TIMING_FEED ns=(\d+)", log)]
    expiry = [int(x) for x in re.findall(r"TIMING_EXPIRE ns=(\d+)", log)]
    require(len(feeds) == 2 and len(expiry) == 1, "watchdog event count")
    require(0 < feeds[1]-feeds[0] < 32000 and expiry[0]-feeds[1] == 32000,
            "watchdog reload or expiry")
    # Check actual readback and pulse spacing independently of guest verdicts.
    reads = []
    writes = []
    for op, data, value, resp in re.findall(
            r"(WR|RD) addr=0x00000058 size=4 wdata=0x(\w+) -> rdata=0x(\w+) resp=(\d+)", log):
        require(resp == "0", "poll bus response")
        if op == "WR":
            writes.append(int(data, 16))
            reads.append([])
        else:
            require(reads, "read before timer start")
            reads[-1].append(int(value, 16))
    require(writes == [1000, 8000], "wrong timer configuration")
    fast, slow = reads
    require(len(fast) > 1 and fast[-1] == 1 and not any(fast[:-1]), "early or missing ready")
    require(slow and not any(slow), "slow peripheral became ready before timeout")
    edges = re.findall(r"t=(\d+) irq -> ([01])", log)
    require([v for _, v in edges] == ["1", "0"] * 9, "missing SV edges")
    times = [int(t) for t, _ in edges[2:]]
    require(all(b-a == 4000 for a, b in zip(times, times[1:])), "wrong burst spacing")
    row.update(fast_polls=len(fast), timeout_polls=len(slow))
    r = row["report"]
    require((r["irq_rises"], r["irq_delivered"], r["irq_recovered"]) == (9, 2, 8),
            "expected watchdog and eight coalesced pulses")
    row.update(feed_gap_ns=feeds[1]-feeds[0], expiry_ns=expiry[0]-feeds[1])


def summarize(rows):
    summary = {}
    for q in sorted({r["quantum_ns"] for r in rows}):
        trials = [r for r in rows if r["quantum_ns"] == q and r["case"] == "interval"]
        wall = [r["seconds"] * 1000 for r in trials]
        gaps = [gap for r in trials for gap in r["dut_ns"]]
        quartiles = statistics.quantiles(wall, method="inclusive") if len(wall) > 1 else [wall[0]]*3
        summary[str(q)] = dict(samples=len(gaps), median_ms=statistics.median(wall),
                               iqr_ms=quartiles[2]-quartiles[0], min_ns=min(gaps),
                               median_ns=statistics.median(gaps), max_ns=max(gaps))
        if q:
            errors = sorted(abs(gap-1000) for gap in gaps)
            summary[str(q)].update(p95_abs_ns=errors[(95*len(errors)-1)//100],
                                   mean_abs_ns=statistics.mean(errors),
                                   max_abs_ns=errors[-1])
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repeat", type=int, default=5)
    parser.add_argument("--output", type=Path, default=SIM / "tests/results/p0d" / str(time.time_ns()))
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be positive")
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    print("Timing logs:", root, flush=True)
    rows = []
    for i in range(args.repeat):
        # Reverse traversal on alternate passes to reduce order bias.
        schedule = [("interval", q) for q in (0, 1000, 2000, 10000)]
        schedule += [("timing", q) for q in (1000, 2000)]
        for case, q in (reversed(schedule) if i % 2 else schedule):
            path = root / f"{i}-{case}-{q}"
            print(path.name, flush=True)
            row = run(path, case, q)
            rows.append(dict(trial=i, **row))
    summary = summarize(rows)
    data = dict(simv=str(SIMV), qemu=str(QEMU), shift=3, repeat=args.repeat,
                summary=summary, runs=rows)
    (root / "timing.json").write_text(json.dumps(data, indent=2) + "\n")
    print(json.dumps(summary, indent=2))
    print(f"TIMING: {len(rows)}/{len(rows)} PASS")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Fixed-workload performance benchmark runner for the vcore bridge.

Cases:
  perf_bridge : P1 pure ABI/DPI microbenchmark (VCS SV + C mock producer)
  perf_rtl    : P2 standalone SV/RTL DDR responder (simv_ddr, self-terminating)

Key properties:
  - fixed transaction/cycle workload, self-terminating (no sleep/kill timing);
  - per-run unique shm + log directory (parallel-safe);
  - separate wall / CPU measurements for simv and peer process;
  - validates txns/sim-time before accepting a sample;
  - reports median / IQR / CV; raw JSON saved on request.
"""
import argparse
import json
import math
import os
import platform
import re
import select
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SIM_DIR = HERE.parent
sys.path.insert(0, str(SIM_DIR))
from smoke_checks import check_simv_exit

TIME_BIN = "/usr/bin/time"


def eprint(*a):
    print(*a, file=sys.stderr)


def spawn_logged(cmd, stdout_path, stderr_path):
    """Start cmd with logs redirected; return (Popen, spawn_monotonic_time)."""
    with open(stdout_path, "w") as out, open(stderr_path, "w") as err:
        t0 = time.monotonic()
        p = subprocess.Popen(cmd, cwd=str(SIM_DIR), stdout=out, stderr=err)
    return p, t0


def wait_many(procs, timeout):
    """Wait for list of (name, Popen, spawn_t) with per-process rusage.

    Uses pidfd + select when available for accurate exit timestamps without
    polling sleeps.  Returns dict name -> {rc, wall, ru, timed_out}.
    """
    entries = {}
    for name, p, spawn_t in procs:
        entries[p.pid] = [name, p, spawn_t, None]
    results = {}
    use_pidfd = hasattr(os, "pidfd_open")
    deadline = time.monotonic() + timeout
    timed_out = False

    if use_pidfd:
        fds = {}
        for pid in list(entries):
            try:
                fds[os.pidfd_open(pid)] = pid
            except OSError:
                use_pidfd = False
                break
        if use_pidfd:
            while entries:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    timed_out = True
                    break
                try:
                    ready, _, _ = select.select(list(fds.keys()), [], [], remaining)
                except InterruptedError:
                    continue
                now = time.monotonic()
                if not ready:
                    timed_out = True
                    break
                for fd in ready:
                    pid = fds.pop(fd)
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                    if pid not in entries:
                        continue
                    name, p, spawn_t, _ = entries[pid]
                    wpid, status, ru = os.wait4(pid, 0)
                    rc = os.waitstatus_to_exitcode(status)
                    p.returncode = rc
                    results[name] = {
                        "rc": rc, "wall": now - spawn_t, "ru": ru,
                        "timed_out": False,
                    }
                    del entries[pid]
        else:
            for fd in list(fds):
                try:
                    os.close(fd)
                except OSError:
                    pass

    if not use_pidfd:
        # Fallback: blocking wait4 per process (less accurate multi-process wall).
        for pid, (name, p, spawn_t, _) in list(entries.items()):
            try:
                wpid, status, ru = os.wait4(pid, 0)
                rc = os.waitstatus_to_exitcode(status)
                p.returncode = rc
                results[name] = {
                    "rc": rc, "wall": time.monotonic() - spawn_t,
                    "ru": ru, "timed_out": False,
                }
                del entries[pid]
            except ChildProcessError:
                del entries[pid]

    if entries:
        timed_out = True
        now = time.monotonic()
        for pid, (name, p, spawn_t, _) in list(entries.items()):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                wpid, status, ru = os.wait4(pid, 0)
                rc = os.waitstatus_to_exitcode(status)
            except ChildProcessError:
                rc = -9
                ru = None
            p.returncode = rc
            results[name] = {
                "rc": rc, "wall": now - spawn_t, "ru": ru,
                "timed_out": True,
            }
    return results, timed_out


def wait_pid_exit(p, spawn_t, timeout):
    """Wait for a single Popen to exit; return {rc, wall, ru, timed_out}."""
    deadline = time.monotonic() + timeout
    use_pidfd = hasattr(os, "pidfd_open")
    fd = None
    if use_pidfd:
        try:
            fd = os.pidfd_open(p.pid)
        except OSError:
            use_pidfd = False
    if use_pidfd:
        try:
            remaining = max(0.0, deadline - time.monotonic())
            ready, _, _ = select.select([fd], [], [], remaining)
            if not ready:
                os.kill(p.pid, signal.SIGKILL)
                wpid, status, ru = os.wait4(p.pid, 0)
                p.returncode = os.waitstatus_to_exitcode(status)
                return {"rc": p.returncode, "wall": time.monotonic() - spawn_t,
                        "ru": ru, "timed_out": True}
            now = time.monotonic()
            wpid, status, ru = os.wait4(p.pid, 0)
            rc = os.waitstatus_to_exitcode(status)
            p.returncode = rc
            return {"rc": rc, "wall": now - spawn_t, "ru": ru,
                    "timed_out": False}
        finally:
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
    # fallback polling
    while time.monotonic() < deadline:
        wpid, status, ru = os.wait4(p.pid, os.WNOHANG)
        if wpid == p.pid:
            now = time.monotonic()
            rc = os.waitstatus_to_exitcode(status)
            p.returncode = rc
            return {"rc": rc, "wall": now - spawn_t, "ru": ru,
                    "timed_out": False}
        time.sleep(0.005)
    os.kill(p.pid, signal.SIGKILL)
    wpid, status, ru = os.wait4(p.pid, 0)
    p.returncode = os.waitstatus_to_exitcode(status)
    return {"rc": p.returncode, "wall": time.monotonic() - spawn_t,
            "ru": ru, "timed_out": True}


def terminate_and_wait(p, timeout=3.0):
    """Terminate a still-running child and reap it (returns dict or None)."""
    if p is None or p.returncode is not None:
        return None
    t0 = time.monotonic()
    try:
        p.terminate()
    except ProcessLookupError:
        pass
    res = wait_pid_exit(p, t0, timeout)
    if res["timed_out"]:
        try:
            os.kill(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        # already waited/killed in wait_pid_exit; ok
    return res


def cpu_of(res):
    ru = res.get("ru")
    if ru is None:
        return None
    return ru.ru_utime + ru.ru_stime


def parse_bridge_log(path):
    txt = Path(path).read_text(errors="replace")
    m = re.search(r"PERF_BRIDGE_DONE\s+txns=(\d+)\s+cycles=(\d+)\s+"
                  r"service_cycles=(\d+)\s+sim_time_raw=(\d+)\s+"
                  r"service_time_raw=(\d+)", txt)
    if not m:
        return None
    return {
        "txns": int(m.group(1)),
        "cycles": int(m.group(2)),
        "service_cycles": int(m.group(3)),
        "sim_time_raw": int(m.group(4)),
        "service_time_raw": int(m.group(5)),
    }


def parse_mock_log(path):
    txt = Path(path).read_text(errors="replace")
    m = re.search(r"MOCK_DONE\s+sent=(\d+)\s+recvd=(\d+)", txt)
    if not m:
        return None
    return {"sent": int(m.group(1)), "recvd": int(m.group(2))}


def parse_vcore_finish(path):
    txt = Path(path).read_text(errors="replace")
    m = re.search(r"VCORE_FINISH\s+code=(\d+)\s+txns=(\d+)\s+sim_time=(\d+)", txt)
    if not m:
        return None
    return {"finish_code": int(m.group(1)), "txns": int(m.group(2)),
            "sim_time_reported": int(m.group(3))}


def parse_simv_report(path):
    txt = Path(path).read_text(errors="replace")
    tm = re.search(r"\nTime:\s+(\d+)\s+ps", txt)
    if not tm:
        tm = re.search(r"^DDR_SIM_TIME_PS=(\d+)$", txt, re.M)
    cpu = re.search(r"CPU Time:\s+([0-9.]+)\s+seconds", txt)
    return {
        "sim_time_ps": int(tm.group(1)) if tm else None,
        "simv_cpu_report": float(cpu.group(1)) if cpu else None,
    }


def run_perf_bridge_once(workdir, run_idx, txns, timeout):
    tag = f"{os.getpid()}_{run_idx}_{time.time_ns()}"
    shm = f"/dev/shm/vcore_perf_bridge_{tag}"
    for f in (shm,):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass

    simv_log = workdir / "simv.log"
    simv_err = workdir / "simv.err"
    mock_log = workdir / "mock.log"
    mock_err = workdir / "mock.err"
    simv_time = workdir / "simv.time"
    mock_time = workdir / "mock.time"

    simv_cmd = [
        str(SIM_DIR / "perf_bridge_simv"),
        f"+DPI_SHM={shm}", f"+PERF_TXNS={txns}",
    ]
    mock_cmd = [
        str(SIM_DIR / "perf/bridge_mock"),
        "--shm", shm, "--txns", str(txns), "--timeout", str(timeout),
    ]

    ps, ts = spawn_logged(simv_cmd, simv_log, simv_err)
    pm, tm = spawn_logged(mock_cmd, mock_log, mock_err)
    res, timed_out = wait_many([("simv", ps, ts), ("mock", pm, tm)], timeout)

    try:
        os.unlink(shm)
    except FileNotFoundError:
        pass

    slog = parse_bridge_log(simv_log)
    mlog = parse_mock_log(mock_log)
    rs = res.get("simv", {})
    rm = res.get("mock", {})

    valid = True
    reasons = []
    if timed_out:
        valid = False
        reasons.append("timeout")
    if rs.get("rc") != 0:
        valid = False
        reasons.append(f"simv_rc={rs.get('rc')}")
    if rm.get("rc") != 0:
        valid = False
        reasons.append(f"mock_rc={rm.get('rc')}")
    if not slog or slog["txns"] != txns:
        valid = False
        reasons.append(f"bad_simv_log={slog}")
    if not mlog or mlog["sent"] != txns or mlog["recvd"] != txns:
        valid = False
        reasons.append(f"bad_mock_log={mlog}")

    metrics = {}
    if rs:
        metrics.update({
            "wall": rs["wall"],
            "simv_cpu": cpu_of(rs),
            "simv_user": rs["ru"].ru_utime if rs.get("ru") else None,
            "simv_sys": rs["ru"].ru_stime if rs.get("ru") else None,
        })
    if rm.get("ru"):
        metrics["mock_cpu"] = cpu_of(rm)
    if slog:
        metrics.update({
            "txns": slog["txns"],
            "service_cycles": slog["service_cycles"],
            "sim_time_raw": slog["sim_time_raw"],
            "service_time_raw": slog["service_time_raw"],
        })
        if slog["txns"] and "simv_cpu" in metrics:
            metrics["simv_cpu_per_txn_us"] = metrics["simv_cpu"] / slog["txns"] * 1e6
            metrics["cycles_per_txn"] = slog["service_cycles"] / slog["txns"]
            metrics["sim_time_raw_per_txn"] = slog["service_time_raw"] / slog["txns"]
    # keep logs on failure for debugging
    if not valid:
        try:
            keep_dir = Path(tempfile.mkdtemp(prefix="vcore_perf_fail_"))
            shutil.copytree(workdir, keep_dir / "run")
            eprint(f"perf: failed run logs kept at {keep_dir}")
        except Exception:
            pass
    else:
        shutil.rmtree(workdir, ignore_errors=True)
    return {"valid": valid, "reasons": reasons, "metrics": metrics}


def run_perf_rtl_once(workdir, run_idx, timeout):
    log = workdir / "simv_ddr.log"
    err = workdir / "simv_ddr.err"
    tag = f"{os.getpid()}_{run_idx}_{time.time_ns()}"
    shm = f"/dev/shm/vcore_perf_rtl_shm_{tag}"
    ram = workdir / "ram"
    for f in (shm,):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass
    with open(ram, "wb") as fobj:
        fobj.truncate(1024 * 1024)
    cmd = [str(SIM_DIR / "simv_ddr"), f"+DPI_SHM={shm}", f"+DPI_RAM={ram}"]
    p, t0 = spawn_logged(cmd, log, err)
    res, timed_out = wait_many([("simv", p, t0)], timeout)
    rs = res.get("simv", {})
    rc = rs.get("rc")
    try:
        os.unlink(shm)
    except FileNotFoundError:
        pass

    txt = log.read_text(errors="replace")
    rep = parse_simv_report(log)
    valid = True
    reasons = []
    if timed_out:
        valid = False
        reasons.append("timeout")
    if rc != 0:
        valid = False
        reasons.append(f"rc={rc}")
    if "DDR TEST: PASS" not in txt:
        valid = False
        reasons.append("no_ddr_pass")
    if not rep["sim_time_ps"] or rep["sim_time_ps"] != 1162000:
        valid = False
        reasons.append(f"unexpected_sim_time={rep['sim_time_ps']}")

    metrics = {}
    if rs.get("ru"):
        metrics.update({"wall": rs["wall"], "simv_cpu": cpu_of(rs),
                        "simv_user": rs["ru"].ru_utime,
                        "simv_sys": rs["ru"].ru_stime})
    metrics.update(rep)
    if not valid:
        try:
            keep_dir = Path(tempfile.mkdtemp(prefix="vcore_perf_fail_"))
            shutil.copytree(workdir, keep_dir / "run")
            eprint(f"perf: failed run logs kept at {keep_dir}")
        except Exception:
            pass
    else:
        shutil.rmtree(workdir, ignore_errors=True)
    return {"valid": valid, "reasons": reasons, "metrics": metrics}


def run_perf_mmio_once(workdir, run_idx, mmio_iters, timeout):
    tag = f"{os.getpid()}_{run_idx}_{time.time_ns()}"
    shm = f"/dev/shm/vcore_perf_mmio_{tag}"
    expected_txns = 2 * mmio_iters + 1
    for f in (shm,):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass

    simv_log = workdir / "simv.log"
    simv_err = workdir / "simv.err"
    qemu_log = workdir / "qemu.log"
    qemu_err = workdir / "qemu.err"

    simv_cmd = [
        str(SIM_DIR / "simv"),
        "+UVM_TESTNAME=m2_smoke_test",
        f"+DPI_SHM={shm}",
        "+DPI_QUIET",
    ]
    qemu_bin = os.environ.get(
        "QEMU_BIN",
        str(SIM_DIR.parent.parent / "qemu/build/qemu-system-aarch64"),
    )
    qemu_cmd = [
        qemu_bin,
        "-M", "virt,uvm-proxy=on,gic-version=3",
        "-cpu", "cortex-a57", "-m", "256",
        "-kernel", str(SIM_DIR / "guest/perf_mmio.elf"),
        "-serial", "none", "-display", "none", "-monitor", "none",
        "-global", f"driver=axi-proxy,property=shm-path,value={shm}",
    ]

    ps, ts = spawn_logged(simv_cmd, simv_log, simv_err)
    ready_deadline = time.monotonic() + min(30.0, timeout)
    ready = False
    while time.monotonic() < ready_deadline:
        if simv_log.exists() and "bridge ready" in simv_log.read_text(errors="replace"):
            ready = True
            break
        if ps.poll() is not None:
            break
        time.sleep(0.005)

    qemu = None
    qemu_t0 = None
    timed_out = False
    if ready and ps.poll() is None:
        qemu, qemu_t0 = spawn_logged(qemu_cmd, qemu_log, qemu_err)
        rs = wait_pid_exit(ps, ts, timeout)
        timed_out = rs["timed_out"]
        qemu_res = terminate_and_wait(qemu, 3.0)
    else:
        timed_out = True
        rs = wait_pid_exit(ps, ts, 2.0)
        qemu_res = None

    try:
        os.unlink(shm)
    except FileNotFoundError:
        pass

    fin = parse_vcore_finish(simv_log)
    rep = parse_simv_report(simv_log)
    txt = simv_log.read_text(errors="replace") if simv_log.exists() else ""
    valid = True
    reasons = []
    if timed_out:
        valid = False
        reasons.append("timeout")
    if rs.get("rc") != 0:
        valid = False
        reasons.append(f"simv_rc={rs.get('rc')}")
    if not fin:
        valid = False
        reasons.append("no_vcore_finish")
    else:
        if fin["finish_code"] != 0:
            valid = False
            reasons.append(f"finish_code={fin['finish_code']}")
        if fin["txns"] != expected_txns:
            valid = False
            reasons.append(f"txns={fin['txns']} want {expected_txns}")
    exit_ok, reason = check_simv_exit(txt, rs.get("rc"), not timed_out)
    if not exit_ok:
        valid = False
        reasons.append(reason)

    metrics = {}
    if rs.get("ru"):
        metrics.update({
            "wall": rs["wall"],
            "simv_cpu": cpu_of(rs),
            "simv_user": rs["ru"].ru_utime,
            "simv_sys": rs["ru"].ru_stime,
        })
    if qemu_res and qemu_res.get("ru"):
        metrics["qemu_cpu"] = cpu_of(qemu_res)
    if fin:
        metrics["txns"] = fin["txns"]
        metrics["finish_code"] = fin["finish_code"]
    metrics.update(rep)
    if metrics.get("simv_cpu") is not None and fin and fin["txns"] > 0:
        metrics["simv_cpu_per_txn_us"] = metrics["simv_cpu"] / fin["txns"] * 1e6
        if rep.get("sim_time_ps") is not None:
            metrics["sim_time_ps_per_txn"] = rep["sim_time_ps"] / fin["txns"]

    if not valid:
        try:
            keep_dir = Path(tempfile.mkdtemp(prefix="vcore_perf_fail_"))
            shutil.copytree(workdir, keep_dir / "run")
            eprint(f"perf: failed run logs kept at {keep_dir}")
        except Exception:
            pass
    else:
        shutil.rmtree(workdir, ignore_errors=True)
    return {"valid": valid, "reasons": reasons, "metrics": metrics}


def run_perf_dma_once(workdir, run_idx, dma_iters, dma_size, timeout):
    tag = f"{os.getpid()}_{run_idx}_{time.time_ns()}"
    shm = f"/dev/shm/vcore_perf_dma_shm_{tag}"
    ram = f"/dev/shm/vcore_perf_dma_ram_{tag}"
    expected_txns = 20 * dma_iters + 1
    for f in (shm, ram):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass
    try:
        with open(ram, "wb") as f:
            f.truncate(256 * 1024 * 1024)
    except OSError as e:
        return {"valid": False, "reasons": [f"ram_create_failed:{e}"], "metrics": {}}

    simv_log = workdir / "simv.log"
    simv_err = workdir / "simv.err"
    qemu_log = workdir / "qemu.log"
    qemu_err = workdir / "qemu.err"

    simv_cmd = [
        str(SIM_DIR / "simv_dma"),
        "+UVM_TESTNAME=dma_smoke_test",
        f"+DPI_SHM={shm}",
        f"+DPI_RAM={ram}",
        "+DPI_RAM_BASE=40000000",
        "+DPI_RAM_SIZE=10000000",
        "+DPI_QUIET",
    ]
    qemu_bin = os.environ.get(
        "QEMU_BIN",
        str(SIM_DIR.parent.parent / "qemu/build/qemu-system-aarch64"),
    )
    qemu_cmd = [
        qemu_bin,
        "-M", "virt,uvm-proxy=on,gic-version=3,memory-backend=ram",
        "-object",
        f"memory-backend-file,id=ram,size={256 * 1024 * 1024},"
        f"mem-path={ram},share=on",
        "-cpu", "cortex-a57", "-m", "256",
        "-kernel", str(SIM_DIR / "guest/perf_dma.elf"),
        "-serial", "none", "-display", "none", "-monitor", "none",
        "-global", f"driver=axi-proxy,property=shm-path,value={shm}",
    ]

    ps, ts = spawn_logged(simv_cmd, simv_log, simv_err)
    ready_deadline = time.monotonic() + min(30.0, timeout)
    ready = False
    while time.monotonic() < ready_deadline:
        if simv_log.exists() and "bridge ready" in simv_log.read_text(errors="replace"):
            ready = True
            break
        if ps.poll() is not None:
            break
        time.sleep(0.005)

    qemu = None
    if ready and ps.poll() is None:
        qemu, _ = spawn_logged(qemu_cmd, qemu_log, qemu_err)
        rs = wait_pid_exit(ps, ts, timeout)
        timed_out = rs["timed_out"]
        qemu_res = terminate_and_wait(qemu, 3.0)
    else:
        timed_out = True
        rs = wait_pid_exit(ps, ts, 2.0)
        qemu_res = None

    for f in (shm, ram):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass

    fin = parse_vcore_finish(simv_log)
    rep = parse_simv_report(simv_log)
    txt = simv_log.read_text(errors="replace") if simv_log.exists() else ""
    valid = True
    reasons = []
    if timed_out:
        valid = False
        reasons.append("timeout")
    if rs.get("rc") != 0:
        valid = False
        reasons.append(f"simv_rc={rs.get('rc')}")
    if not fin:
        valid = False
        reasons.append("no_vcore_finish")
    else:
        if fin["finish_code"] != 0:
            valid = False
            reasons.append(f"finish_code={fin['finish_code']}")
        if fin["txns"] < expected_txns or fin["txns"] > expected_txns + 4:
            valid = False
            reasons.append(f"txns={fin['txns']} want {expected_txns}..{expected_txns+4}")
    exit_ok, reason = check_simv_exit(txt, rs.get("rc"), not timed_out)
    if not exit_ok:
        valid = False
        reasons.append(reason)

    metrics = {}
    if rs.get("ru"):
        metrics.update({
            "wall": rs["wall"],
            "simv_cpu": cpu_of(rs),
            "simv_user": rs["ru"].ru_utime,
            "simv_sys": rs["ru"].ru_stime,
        })
    if qemu_res and qemu_res.get("ru"):
        metrics["qemu_cpu"] = cpu_of(qemu_res)
    if fin:
        metrics["txns"] = fin["txns"]
        metrics["finish_code"] = fin["finish_code"]
    metrics.update(rep)
    total_bytes = dma_iters * dma_size
    if metrics.get("simv_cpu") is not None:
        metrics["simv_cpu_per_kb_us"] = metrics["simv_cpu"] / (total_bytes / 1024.0) * 1e6
    if rep.get("sim_time_ps"):
        metrics["sim_time_ps_per_kb"] = rep["sim_time_ps"] / (total_bytes / 1024.0)

    if not valid:
        try:
            keep_dir = Path(tempfile.mkdtemp(prefix="vcore_perf_fail_"))
            shutil.copytree(workdir, keep_dir / "run")
            eprint(f"perf: failed run logs kept at {keep_dir}")
        except Exception:
            pass
    else:
        shutil.rmtree(workdir, ignore_errors=True)
    return {"valid": valid, "reasons": reasons, "metrics": metrics}


def stats(vals):
    vals = sorted(x for x in vals if x is not None)
    n = len(vals)
    if n == 0:
        return None
    mean = sum(vals) / n
    sd = statistics.pstdev(vals) if n > 1 else 0.0
    def pct(p):
        return vals[min(n - 1, max(0, int(round(p * (n - 1)))))]
    return {
        "n": n, "mean": mean, "sd": sd,
        "cv_pct": (sd / mean * 100.0) if mean else 0.0,
        "min": vals[0], "p25": pct(0.25), "median": statistics.median(vals),
        "p75": pct(0.75), "max": vals[-1],
    }


def build_targets(cases, mmio_iters=10000, dma_iters=4, dma_size=4096):
    targets = []
    if "perf_bridge" in cases:
        targets += ["perf_bridge_simv", "perf/bridge_mock"]
    if "perf_rtl" in cases:
        targets += ["simv_ddr"]
    if "perf_mmio" in cases:
        targets += ["simv", "guest/perf_mmio.elf"]
    if "perf_dma" in cases:
        targets += ["simv_dma", "guest/perf_dma.elf"]
    if not targets:
        return
    cmd = ["make", "-s"] + targets
    print(f"[build] {' '.join(cmd)}", flush=True)
    r = subprocess.run(cmd, cwd=str(SIM_DIR))
    if r.returncode != 0:
        raise SystemExit(f"build failed: rc={r.returncode}")
    if "perf_mmio" in cases:
        # keep guest workload count in sync with --mmio-iters
        r = subprocess.run(
            ["make", "-s", "-B", "guest/perf_mmio.elf",
             f"PERF_MMIO_ITERS={mmio_iters}"],
            cwd=str(SIM_DIR))
        if r.returncode != 0:
            raise SystemExit(f"build perf_mmio.elf failed: rc={r.returncode}")
    if "perf_dma" in cases:
        r = subprocess.run(
            ["make", "-s", "-B", "guest/perf_dma.elf",
             f"PERF_DMA_ITERS={dma_iters}", f"PERF_DMA_SIZE={dma_size}"],
            cwd=str(SIM_DIR))
        if r.returncode != 0:
            raise SystemExit(f"build perf_dma.elf failed: rc={r.returncode}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--case", default="all",
                    choices=["perf_bridge", "perf_rtl", "perf_mmio",
                             "perf_dma", "all"])
    ap.add_argument("--runs", type=int, default=20)
    ap.add_argument("--warmup", type=int, default=2)
    ap.add_argument("--txns", type=int, default=100000,
                    help="transaction count for perf_bridge")
    ap.add_argument("--mmio-iters", type=int, default=10000,
                    help="guest write+read iterations for perf_mmio")
    ap.add_argument("--dma-iters", type=int, default=4,
                    help="DMA copy iterations for perf_dma")
    ap.add_argument("--dma-size", type=int, default=4096,
                    help="bytes per DMA copy for perf_dma")
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument("--json", default=None)
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()

    cases = (["perf_bridge", "perf_rtl", "perf_mmio", "perf_dma"]
             if args.case == "all" else [args.case])

    if not args.no_build:
        build_targets(cases, args.mmio_iters, args.dma_iters, args.dma_size)
    if "perf_bridge" in cases:
        for p in [SIM_DIR / "perf_bridge_simv", SIM_DIR / "perf/bridge_mock"]:
            if not p.exists():
                raise SystemExit(f"missing binary {p}; run make {p.name}")
    if "perf_rtl" in cases and not (SIM_DIR / "simv_ddr").exists():
        raise SystemExit("missing binary simv_ddr; run make simv_ddr")
    if "perf_mmio" in cases:
        for p in [SIM_DIR / "simv", SIM_DIR / "guest/perf_mmio.elf"]:
            if not p.exists():
                raise SystemExit(f"missing binary {p}")
    if "perf_dma" in cases:
        for p in [SIM_DIR / "simv_dma", SIM_DIR / "guest/perf_dma.elf"]:
            if not p.exists():
                raise SystemExit(f"missing binary {p}")

    base_root = Path(tempfile.mkdtemp(prefix="vcore_perf_"))
    results = {}
    any_invalid = False
    for case in cases:
        samples = []
        total = args.warmup + args.runs
        print(f"\n=== case {case}: warmup={args.warmup} runs={args.runs} ===",
              flush=True)
        for i in range(total):
            wd = base_root / f"{case}_{i}"
            wd.mkdir(parents=True, exist_ok=True)
            if case == "perf_bridge":
                rec = run_perf_bridge_once(wd, i, args.txns, args.timeout)
            elif case == "perf_rtl":
                rec = run_perf_rtl_once(wd, i, args.timeout)
            elif case == "perf_mmio":
                rec = run_perf_mmio_once(wd, i, args.mmio_iters, args.timeout)
            else:
                rec = run_perf_dma_once(wd, i, args.dma_iters, args.dma_size,
                                        args.timeout)
            phase = "warmup" if i < args.warmup else "run"
            if not rec["valid"]:
                print(f"[{phase} {i}] INVALID: {';'.join(rec['reasons'])}",
                      flush=True)
            elif i >= args.warmup:
                m = rec["metrics"]
                print(f"[{phase} {i}] wall={m.get('wall', 0):.3f}s "
                      f"simv_cpu={m.get('simv_cpu', 0):.3f}s "
                      f"txns={m.get('txns', '-')}",
                      flush=True)
            if i >= args.warmup:
                if rec["valid"]:
                    samples.append(rec["metrics"])
                else:
                    any_invalid = True
        if args.keep:
            print(f"[keep] logs under {base_root / case}")
        if case == "perf_bridge":
            txns = args.txns
        elif case == "perf_mmio":
            txns = 2 * args.mmio_iters + 1
        elif case == "perf_dma":
            txns = 20 * args.dma_iters + 1
        else:
            txns = None
        result = {"runs": args.runs, "warmup": args.warmup,
                  "valid": len(samples), "invalid": args.runs - len(samples),
                  "txns": txns, "metrics": {}, "samples": samples}
        keys = sorted({k for s in samples for k in s.keys()})
        for k in keys:
            st = stats([s.get(k) for s in samples])
            if st:
                result["metrics"][k] = st
        results[case] = result
        print(f"--- summary {case}: valid {len(samples)}/{args.runs} ---")
        for k, st in result["metrics"].items():
            if k in ("simv_cpu_per_txn_us", "cycles_per_txn",
                     "sim_time_raw_per_txn", "txns", "finish_code",
                     "sim_time_ps_per_txn", "simv_cpu_per_kb_us",
                     "sim_time_ps_per_kb"):
                continue
            print(f"  {k:16s} median={st['median']:.4f} "
                  f"IQR=[{st['p25']:.4f},{st['p75']:.4f}] "
                  f"mean={st['mean']:.4f} cv={st['cv_pct']:.1f}% "
                  f"min={st['min']:.4f} max={st['max']:.4f}")
        for k in ("simv_cpu_per_txn_us", "cycles_per_txn",
                  "sim_time_raw_per_txn", "sim_time_ps_per_txn",
                  "simv_cpu_per_kb_us", "sim_time_ps_per_kb"):
            if k in result["metrics"]:
                st = result["metrics"][k]
                print(f"  {k:16s} median={st['median']:.6f} "
                      f"IQR=[{st['p25']:.6f},{st['p75']:.6f}] "
                      f"cv={st['cv_pct']:.1f}%")

    out = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "host": platform.node(),
        "platform": platform.platform(),
        "cpu_count": os.cpu_count(),
        "loadavg": os.getloadavg(),
        "cases": results,
    }
    if args.json:
        Path(args.json).write_text(json.dumps(out, indent=2))
        print(f"\nwrote {args.json}")
    if not args.keep:
        shutil.rmtree(base_root, ignore_errors=True)
    if any_invalid:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

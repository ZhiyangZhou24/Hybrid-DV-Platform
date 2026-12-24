#!/usr/bin/env python3
"""Bounded lifecycle supervisor for one QEMU + one simulator (SV) instance.

CORE-01: every QEMU/SV launch script can share this bounded startup, exit,
log-drain and cleanup policy.  It only signals process groups it created
(start_new_session=True), never global process names or shared /dev/shm.
The JSON metadata records both leader exit codes, PGIDs, live group-member
cleanup, timeout stage/reason and log paths.

CORE-R1-01: the saved PGID is the ownership unit.  A leader exiting early does
not prove the group is empty; every exit path scans /proc for live members
(ignoring zombies), sends TERM, waits bounded, then KILL, and verifies empty.
CORE-R1-02: READY, run, both exit-grace directions and log drain are capped by
the single overall deadline; timeout cleanup is itself bounded.
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

SIGNAMES = {getattr(signal, n): n for n in dir(signal) if n.startswith("SIG") and isinstance(getattr(signal, n), int)}


class SupervisorSignal(Exception):
    pass


def _on_signal(signum, _frame):
    raise SupervisorSignal(f"signal:{SIGNAMES.get(signum, signum)}")


def now():
    return time.monotonic()


def rc_desc(rc):
    if rc is None:
        return None
    if rc < 0:
        return f"signal:{SIGNAMES.get(-rc, -rc)}"
    return f"exit:{rc}"


def group_members(pgid):
    """Return sorted live (non-zombie) PIDs whose process group is pgid.

    Unlike os.killpg(pgid, 0), this still detects orphaned descendants after
    the group leader has been reaped.  /proc/<pid>/stat is authoritative for
    PGID/state; fall back to killpg(0) only if /proc is unavailable.
    """
    if not pgid:
        return []
    members = []
    try:
        entries = list(os.scandir("/proc"))
    except Exception:
        try:
            os.killpg(pgid, 0)
            return [pgid]
        except ProcessLookupError:
            return []
        except PermissionError:
            return [pgid]
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            data = Path("/proc", entry.name, "stat").read_text()
            rp = data.rfind(")")
            if rp < 0:
                continue
            rest = data[rp + 2:].split()
            # rest: state ppid pgrp ...
            if len(rest) < 3:
                continue
            state = rest[0]
            pgrp = int(rest[2])
            if pgrp == pgid and state != "Z":
                members.append(int(entry.name))
        except (FileNotFoundError, ProcessLookupError, PermissionError,
                ValueError, IndexError, OSError):
            continue
    return sorted(set(members))


def _signal_group(pgid, sig, meta, label):
    try:
        os.killpg(pgid, sig)
        return True
    except ProcessLookupError:
        return False
    except Exception as exc:
        meta.setdefault("cleanup_errors", []).append(f"{label}: signal {sig} pgid {pgid}: {exc}")
        return False


def terminate_group(proc, pgid, grace, meta, label):
    """Sweep this instance's saved PGID, even if the leader already exited.

    Returns (rc, info).  info records whether any live member existed and
    whether TERM/KILL were needed; cleanup_ok is False if live members remain
    after the bounded KILL wait.
    """
    info = {
        "label": label,
        "pgid": pgid,
        "leader_pid": proc.pid if proc is not None else None,
        "members_before": [],
        "term_sent": False,
        "sigkill_sent": False,
        "members_after": [],
        "cleanup_ok": True,
        "elapsed_s": 0.0,
    }
    t_start = now()
    leader_rc = None
    if proc is not None:
        leader_rc = proc.poll()
    before = group_members(pgid)
    leader_alive = proc is not None and leader_rc is None
    live_before = sorted(set(before + ([proc.pid] if leader_alive else [])))
    info["members_before"] = live_before
    info["leader_alive_before"] = leader_alive

    # No live leader and no live group members: nothing to signal.  Still reap
    # a leader that exited since launch (poll above already did).
    if not live_before and not before:
        info["members_after"] = []
        info["elapsed_s"] = round(now() - t_start, 3)
        meta.setdefault("group_cleanup", {})[label] = info
        return leader_rc, info

    info["term_sent"] = _signal_group(pgid, signal.SIGTERM, meta, label)
    term_deadline = now() + max(0.0, grace)
    while True:
        if proc is not None and proc.poll() is not None:
            leader_rc = proc.returncode
        members = group_members(pgid)
        if not members and (proc is None or proc.poll() is not None):
            break
        if now() >= term_deadline:
            break
        time.sleep(0.01)

    if proc is not None and proc.poll() is not None:
        leader_rc = proc.returncode
    remaining = group_members(pgid)
    if remaining:
        info["sigkill_sent"] = _signal_group(pgid, signal.SIGKILL, meta, label)
        kill_deadline = now() + max(1.0, grace)
        while now() < kill_deadline:
            if proc is not None and proc.poll() is not None:
                leader_rc = proc.returncode
            if not group_members(pgid):
                break
            time.sleep(0.01)

    if proc is not None:
        if proc.poll() is None:
            try:
                leader_rc = proc.wait(timeout=0.25)
            except subprocess.TimeoutExpired:
                pass
        if proc.poll() is not None:
            leader_rc = proc.returncode

    after = group_members(pgid)
    info["members_after"] = sorted(set(after + ([proc.pid] if proc is not None and proc.poll() is None else [])))
    info["elapsed_s"] = round(now() - t_start, 3)
    if info["members_after"]:
        info["cleanup_ok"] = False
        meta.setdefault("cleanup_errors", []).append(
            f"{label}: live PGID members remain after bounded cleanup: {info['members_after']}")
        meta.setdefault("leaked_groups", {})[label] = info["members_after"]
    meta.setdefault("group_cleanup", {})[label] = info
    return leader_rc, info


def read_text(path):
    try:
        return Path(path).read_text(errors="replace")
    except FileNotFoundError:
        return ""
    except Exception:
        return ""


def has_marker(path, text):
    return text in read_text(path)


def launch(cmd, args, log_path, label, meta):
    log_path = Path(log_path)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    f = open(log_path, "wb")
    argv = [cmd] + list(args)
    if os.environ.get("SIM_SUPERVISOR_NO_STDBUF") != "1" and shutil.which("stdbuf"):
        argv = ["stdbuf", "-oL"] + argv
    env = os.environ.copy()
    env.setdefault("PYTHONUNBUFFERED", "1")
    proc = subprocess.Popen(argv, stdout=f, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL, start_new_session=True,
                            env=env)
    proc._supervisor_log_file = f  # keep file handle open until process ends
    # start_new_session makes the child a process-group leader: PGID == PID.
    meta.setdefault("commands", {})[label] = argv
    meta.setdefault("pids", {})[label] = proc.pid
    meta.setdefault("pgids", {})[label] = proc.pid
    return proc


def close_proc_files(procs):
    for p in procs:
        if p is None:
            continue
        f = getattr(p, "_supervisor_log_file", None)
        if f is not None:
            try:
                f.flush()
                f.close()
            except Exception:
                pass
            p._supervisor_log_file = None


def wait_exit_before(proc, own_grace, overall_deadline, meta, label):
    """Wait up to min(own_grace, overall_deadline) for proc exit.

    CORE-R2-01: only an exit observed strictly BEFORE the effective absolute
    deadline is a valid natural exit.  If the effective deadline is reached
    first, any later poll is recorded for diagnostics (meta
    post_deadline_exit) but must never turn the timeout into PASS.
    Returns (rc_or_none, deadline_was_overall, timed_out).
    """
    stage_end = now() + max(0.0, own_grace)
    deadline_is_overall = overall_deadline <= stage_end
    effective = overall_deadline if deadline_is_overall else stage_end
    record_late = True
    while True:
        obs = now()
        if obs >= effective:
            late = proc.poll()
            if late is not None and record_late:
                meta.setdefault("post_deadline_exit", {})[label] = {
                    "rc": late, "rc_desc": rc_desc(late),
                }
            return None, deadline_is_overall, True
        rc = proc.poll()
        obs2 = now()
        if rc is not None:
            if obs2 < effective:
                return rc, deadline_is_overall, False
            if record_late:
                meta.setdefault("post_deadline_exit", {})[label] = {
                    "rc": rc, "rc_desc": rc_desc(rc),
                }
            return None, deadline_is_overall, True
        rem = effective - now()
        if rem <= 0:
            continue
        time.sleep(min(0.01, rem))


def main():
    ap = argparse.ArgumentParser(description="Bounded QEMU+SV pair supervisor")
    ap.add_argument("--name", default="sim-pair")
    ap.add_argument("--sv-cmd", required=True)
    ap.add_argument("--sv-arg", action="append", default=[])
    ap.add_argument("--sv-log", required=True)
    ap.add_argument("--sv-ready-marker", default="")
    ap.add_argument("--ready-timeout", type=float, default=15.0)
    ap.add_argument("--qemu-cmd", required=True)
    ap.add_argument("--qemu-arg", action="append", default=[])
    ap.add_argument("--qemu-log", required=True)
    ap.add_argument("--overall-timeout", type=float, default=60.0)
    ap.add_argument("--exit-grace", type=float, default=5.0)
    ap.add_argument("--terminate-grace", type=float, default=0.75)
    ap.add_argument("--drain-ms", type=int, default=100)
    ap.add_argument("--sv-exit-action", choices=["terminate-qemu", "wait"],
                    default="terminate-qemu")
    ap.add_argument("--qemu-exit-action", choices=["wait-sv", "terminate-sv"],
                    default="wait-sv")
    ap.add_argument("--require-text", action="append", default=[],
                    help="LOG::exact text that must exist after log drain")
    ap.add_argument("--forbid-text", action="append", default=[],
                    help="LOG::python regex that must NOT exist after log drain")
    ap.add_argument("--meta-file", required=True)
    ap.add_argument("--shm", default="")
    args = ap.parse_args()

    t0 = now()
    deadline = t0 + max(0.0, args.overall_timeout)
    for _sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(_sig, _on_signal)
    meta = {
        "name": args.name,
        "status": "FAIL",
        "reason": "not_started",
        "timeout_stage": None,
        "elapsed_s": 0.0,
        "timeout_s": args.overall_timeout,
        "ready_timeout_s": args.ready_timeout,
        "exit_grace_s": args.exit_grace,
        "terminate_grace_s": args.terminate_grace,
        "require_exit_action": {"sv": args.sv_exit_action, "qemu": args.qemu_exit_action},
        "logs": {"sv": args.sv_log, "qemu": args.qemu_log},
        "shm": args.shm,
        "sv_rc": None,
        "qemu_rc": None,
        "sv_rc_desc": None,
        "qemu_rc_desc": None,
        "pids": {},
        "pgids": {},
        "group_cleanup": {},
        "commands": {},
        "markers": [],
        "forbidden": [],
        "cleanup_errors": [],
    }
    meta_path = Path(args.meta_file)
    meta_path.parent.mkdir(parents=True, exist_ok=True)

    def finish(status, reason):
        meta["status"] = status
        meta["reason"] = reason
        meta["elapsed_s"] = round(now() - t0, 3)
        meta_path.write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n")
        print(f"SIM_SUPERVISOR: {status} name={args.name} reason={reason} "
              f"sv_rc={meta['sv_rc_desc']} qemu_rc={meta['qemu_rc_desc']} "
              f"elapsed={meta['elapsed_s']:.3f}s")
        return 0 if status == "PASS" else 1

    sv = None
    qemu = None

    def cleanup_all(reason):
        """Always sweep both saved PGIDs; return cleanup_ok and updated reason."""
        nonlocal sv, qemu
        cleanup_ok = True
        # Save liveness before sweeps so metadata flags stay meaningful.
        sv_live = sv is not None and (sv.poll() is None or bool(group_members(sv.pid)))
        qemu_live = qemu is not None and (qemu.poll() is None or bool(group_members(qemu.pid)))
        if sv is not None:
            sv_rc_new, sv_info = terminate_group(sv, meta["pgids"].get("sv", sv.pid),
                                                 args.terminate_grace, meta, "sv")
            if sv_rc_new is not None:
                meta["sv_rc"] = sv_rc_new
            if meta["sv_rc"] is None and sv.poll() is not None:
                meta["sv_rc"] = sv.poll()
            meta["sv_rc_desc"] = rc_desc(meta["sv_rc"])
            cleanup_ok = cleanup_ok and sv_info["cleanup_ok"]
            if reason == "sv_hang_after_qemu_exit" or (
                    reason == "overall_timeout" and meta.get("timeout_stage") == "exit_wait_sv"):
                if sv_info["term_sent"] or sv_info["sigkill_sent"] or sv_live:
                    meta["sv_killed_after_qemu_exit"] = True
            if reason in ("overall_timeout", "qemu_error", "sv_error", "sv_ready_timeout",
                          "sv_exited_before_ready", "supervisor_signal", "supervisor_exception",
                          "group_cleanup_failed") and (sv_info["term_sent"] or sv_live):
                meta["sv_killed_on_abort"] = True
        if qemu is not None:
            qemu_rc_new, qemu_info = terminate_group(qemu, meta["pgids"].get("qemu", qemu.pid),
                                                     args.terminate_grace, meta, "qemu")
            if qemu_rc_new is not None:
                meta["qemu_rc"] = qemu_rc_new
            if meta["qemu_rc"] is None and qemu.poll() is not None:
                meta["qemu_rc"] = qemu.poll()
            meta["qemu_rc_desc"] = rc_desc(meta["qemu_rc"])
            cleanup_ok = cleanup_ok and qemu_info["cleanup_ok"]
            if reason == "sv_exit_clean" and (qemu_info["term_sent"] or qemu_live):
                meta["qemu_terminated_after_sv_exit"] = True
            if reason in ("overall_timeout", "qemu_error", "sv_error", "sv_ready_timeout",
                          "sv_exited_before_ready", "supervisor_signal", "supervisor_exception",
                          "group_cleanup_failed") and (qemu_info["term_sent"] or qemu_live):
                meta["qemu_killed_on_abort"] = True
        # qemu_exit_clean flag for SV sweep (terminate-sv policy).
        if reason == "qemu_exit_clean" and sv is not None:
            sc = meta.get("group_cleanup", {}).get("sv", {})
            if sc.get("term_sent") or sc.get("members_before"):
                meta["sv_terminated_after_qemu_exit"] = True
        if not cleanup_ok:
            meta["pre_cleanup_reason"] = reason
            return False, "group_cleanup_failed"
        return True, reason

    try:
        # Truncate logs at start so stale markers from previous runs cannot pass.
        Path(args.sv_log).parent.mkdir(parents=True, exist_ok=True)
        Path(args.sv_log).write_text("")
        Path(args.qemu_log).parent.mkdir(parents=True, exist_ok=True)
        Path(args.qemu_log).write_text("")
        sv = launch(args.sv_cmd, args.sv_arg, args.sv_log, "sv", meta)

        # ---------------- READY stage (shared overall deadline) ----------------
        if args.sv_ready_marker:
            stage_end = now() + max(0.0, args.ready_timeout)
            ready_is_overall = deadline <= stage_end
            ready_deadline = deadline if ready_is_overall else stage_end
            while True:
                obs = now()
                if obs >= ready_deadline:
                    meta["timeout_stage"] = "ready"
                    prc = sv.poll()
                    if prc is not None:
                        meta["post_deadline_exit"] = {
                            "sv": {"rc": prc, "rc_desc": rc_desc(prc)}}
                    timeout_reason = "overall_timeout" if ready_is_overall else "sv_ready_timeout"
                    if timeout_reason == "overall_timeout":
                        meta["sv_killed_on_abort"] = True
                    else:
                        meta["sv_killed_on_ready_timeout"] = True
                    cleanup_ok, final_reason = cleanup_all(timeout_reason)
                    close_proc_files([sv, qemu])
                    return finish("FAIL", final_reason)
                if has_marker(args.sv_log, args.sv_ready_marker):
                    # Accept only if marker was observed before ready deadline.
                    if now() < ready_deadline:
                        break
                    continue
                prc = sv.poll()
                obs2 = now()
                if prc is not None:
                    if obs2 < ready_deadline:
                        meta["sv_rc"] = prc
                        meta["sv_rc_desc"] = rc_desc(prc)
                        cleanup_ok, final_reason = cleanup_all("sv_exited_before_ready")
                        close_proc_files([sv, qemu])
                        return finish("FAIL", final_reason)
                    meta["post_deadline_exit"] = {
                        "sv": {"rc": prc, "rc_desc": rc_desc(prc)}}
                time.sleep(min(0.01, max(0.0, ready_deadline - now())))

        qemu = launch(args.qemu_cmd, args.qemu_arg, args.qemu_log, "qemu", meta)
        reason = None
        while True:
            if now() >= deadline:
                meta["timeout_stage"] = "run"
                reason = "overall_timeout"
                break
            qrc = qemu.poll()
            src = sv.poll()
            if now() >= deadline:
                # Observation happened at/after overall deadline: record any
                # exit rc but keep timeout failure (CORE-R2-01).
                if qrc is not None:
                    meta.setdefault("post_deadline_exit", {})["qemu"] = {
                        "rc": qrc, "rc_desc": rc_desc(qrc)}
                if src is not None:
                    meta.setdefault("post_deadline_exit", {})["sv"] = {
                        "rc": src, "rc_desc": rc_desc(src)}
                meta["timeout_stage"] = "run"
                reason = "overall_timeout"
                break
            if qrc is not None and src is not None:
                meta["qemu_rc"] = qrc
                meta["sv_rc"] = src
                meta["qemu_rc_desc"] = rc_desc(qrc)
                meta["sv_rc_desc"] = rc_desc(src)
                if qrc != 0:
                    reason = "qemu_error"
                elif src != 0:
                    reason = "sv_error"
                else:
                    reason = "both_exit_clean"
                break
            if qrc is not None:
                meta["qemu_rc"] = qrc
                meta["qemu_rc_desc"] = rc_desc(qrc)
                if qrc != 0:
                    reason = "qemu_error"
                    break
                if args.qemu_exit_action == "terminate-sv":
                    meta["timeout_stage"] = "exit_terminate_sv"
                    reason = "qemu_exit_clean"
                    break
                # wait-sv: bounded by exit_grace AND overall deadline.
                src, grace_is_overall, timed_out = wait_exit_before(
                    sv, args.exit_grace, deadline, meta, "sv")
                if timed_out:
                    meta["timeout_stage"] = "exit_wait_sv"
                    reason = "overall_timeout" if grace_is_overall else "sv_hang_after_qemu_exit"
                    break
                meta["sv_rc"] = src
                meta["sv_rc_desc"] = rc_desc(src)
                if src != 0:
                    reason = "sv_error"
                else:
                    reason = "both_exit_clean"
                break
            if src is not None:
                meta["sv_rc"] = src
                meta["sv_rc_desc"] = rc_desc(src)
                if src != 0:
                    reason = "sv_error"
                    break
                if args.sv_exit_action == "terminate-qemu":
                    meta["timeout_stage"] = "exit_terminate_qemu"
                    reason = "sv_exit_clean"
                    break
                # wait: both sides must exit naturally within exit_grace/overall.
                qrc, grace_is_overall, timed_out = wait_exit_before(
                    qemu, args.exit_grace, deadline, meta, "qemu")
                if timed_out:
                    meta["timeout_stage"] = "exit_wait_qemu"
                    reason = "overall_timeout" if grace_is_overall else "qemu_hang_after_sv_exit"
                    break
                meta["qemu_rc"] = qrc
                meta["qemu_rc_desc"] = rc_desc(qrc)
                if qrc != 0:
                    reason = "qemu_error"
                else:
                    reason = "both_exit_clean"
                break
            time.sleep(0.01)

        # Every exit path sweeps both PGIDs (even leaders that already exited).
        cleanup_ok, final_reason = cleanup_all(reason or "supervisor_exception")
        close_proc_files([sv, qemu])

        # Failure/timeout paths return immediately; only clean candidate runs
        # perform bounded log drain and marker validation.
        failure_reasons = {
            "overall_timeout", "qemu_error", "sv_error",
            "sv_hang_after_qemu_exit", "qemu_hang_after_sv_exit",
            "sv_ready_timeout", "sv_exited_before_ready",
            "group_cleanup_failed", "supervisor_signal", "supervisor_exception",
        }
        if final_reason in failure_reasons:
            return finish("FAIL", final_reason)

        # Drain is capped by remaining overall budget; timeout/error already
        # returned above.
        if args.drain_ms > 0:
            remaining = max(0.0, deadline - now())
            drain_s = min(args.drain_ms / 1000.0, remaining)
            if drain_s > 0:
                time.sleep(drain_s)

        marker_ok = True
        for spec in args.require_text:
            if "::" not in spec:
                meta["markers"].append({"spec": spec, "ok": False, "error": "bad_spec"})
                marker_ok = False
                continue
            path, text = spec.split("::", 1)
            ok = text in read_text(path)
            meta["markers"].append({"path": path, "text": text, "ok": ok})
            if not ok:
                marker_ok = False
        forbid_ok = True
        for spec in args.forbid_text:
            if "::" not in spec:
                meta["forbidden"].append({"spec": spec, "ok": False, "error": "bad_spec"})
                forbid_ok = False
                continue
            path, pattern = spec.split("::", 1)
            try:
                found = re.search(pattern, read_text(path)) is not None
            except re.error as exc:
                meta["forbidden"].append({"path": path, "pattern": pattern,
                                          "ok": False, "error": str(exc)})
                forbid_ok = False
                continue
            meta["forbidden"].append({"path": path, "pattern": pattern, "found": found})
            if found:
                forbid_ok = False

        if not marker_ok:
            return finish("FAIL", "missing_required_marker")
        if not forbid_ok:
            return finish("FAIL", "forbidden_marker")
        return finish("PASS", final_reason)
    except Exception as exc:
        meta.setdefault("errors", []).append(f"{type(exc).__name__}: {exc}")
        meta["reason_detail"] = str(exc)
        base_reason = "supervisor_signal" if isinstance(exc, SupervisorSignal) else "supervisor_exception"
        cleanup_ok, final_reason = cleanup_all(base_reason)
        close_proc_files([sv, qemu])
        return finish("FAIL", final_reason)


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""CORE-01 negative/positive lifecycle tests for scripts/sim_supervisor.py.

Uses only fake SV/QEMU child scripts (no kernel/guest/Verilator assets) so it
runs in any fresh clone.  Verifies normal FINISH + drain, guest early poweroff
without FINISH (SV hang), SV early error, QEMU/SV hangs, bounded cleanup,
parallel-instance isolation, and immediate rerun after failure.
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SUP = REPO / "scripts" / "sim_supervisor.py"


def make_pair(tmp, name, sv_body, qemu_body):
    sv = tmp / f"{name}_sv.py"
    qemu = tmp / f"{name}_qemu.py"
    sv.write_text("#!/usr/bin/env python3\n" + textwrap.dedent(sv_body))
    qemu.write_text("#!/usr/bin/env python3\n" + textwrap.dedent(qemu_body))
    sv.chmod(0o755)
    qemu.chmod(0o755)
    return str(sv), str(qemu)


def make_raw_script(tmp, name, content):
    p = tmp / name
    p.write_text(content)
    p.chmod(0o755)
    return str(p)


def proc_live(pid, wait_s=1.0):
    """True if pid exists as a non-zombie process (after optional short wait)."""
    end = time.monotonic() + wait_s
    while True:
        st = Path(f"/proc/{pid}/stat")
        live = False
        try:
            data = st.read_text()
            rp = data.rfind(")")
            state = data[rp + 2:].split()[0] if rp >= 0 else "?"
            live = state != "Z"
        except (FileNotFoundError, ProcessLookupError):
            live = False
        if not live or time.monotonic() >= end:
            return live
        time.sleep(0.01)


def build_sup_args(tmp, name, sv, qemu, timeout=5.0, grace=0.4,
                   sv_action="terminate-qemu", qemu_action="wait-sv",
                   require=None, forbid=None, extra_args=None,
                   ready_marker="SV_READY", ready_timeout=2.0,
                   terminate_grace=0.25, drain_ms=50):
    logs = tmp / f"{name}_logs"
    logs.mkdir(parents=True, exist_ok=True)
    sv_log = logs / "sv.log"
    qemu_log = logs / "qemu.log"
    uart_log = logs / "uart.log"
    meta = logs / "meta.json"
    args = [sys.executable, str(SUP), "--name", name,
            "--sv-cmd", sv, "--sv-log", str(sv_log),
            "--sv-ready-marker", ready_marker, "--ready-timeout", str(ready_timeout),
            "--qemu-cmd", qemu, "--qemu-log", str(qemu_log),
            "--overall-timeout", str(timeout), "--exit-grace", str(grace),
            "--terminate-grace", str(terminate_grace), "--drain-ms", str(drain_ms),
            "--sv-exit-action", sv_action,
            "--qemu-exit-action", qemu_action,
            "--meta-file", str(meta)]
    for r in (require or []):
        args += ["--require-text", r]
    for r in (forbid or []):
        args += ["--forbid-text", r]
    args += list(extra_args or [])
    return args, meta, sv_log, qemu_log, uart_log


def run_sup(tmp, name, sv, qemu, timeout=5.0, grace=0.4,
            sv_action="terminate-qemu", qemu_action="wait-sv",
            require=None, forbid=None, extra_args=None,
            ready_marker="SV_READY", ready_timeout=2.0,
            terminate_grace=0.25, drain_ms=50):
    args, meta, sv_log, qemu_log, uart_log = build_sup_args(
        tmp, name, sv, qemu, timeout=timeout, grace=grace,
        sv_action=sv_action, qemu_action=qemu_action, require=require,
        forbid=forbid, extra_args=extra_args, ready_marker=ready_marker,
        ready_timeout=ready_timeout, terminate_grace=terminate_grace,
        drain_ms=drain_ms)
    t0 = time.monotonic()
    cp = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        text=True, timeout=15)
    elapsed = time.monotonic() - t0
    m = json.loads(meta.read_text()) if meta.exists() else {}
    return cp, m, elapsed, sv_log, qemu_log, uart_log


def main():
    errors = []
    checks = []

    def check(cond, name, detail=""):
        checks.append(name)
        if not cond:
            errors.append(f"{name}: {detail}")
            print(f"FAIL {name}: {detail}", file=sys.stderr)
        else:
            print(f"PASS {name}")

    with tempfile.TemporaryDirectory(prefix="hdvp-sup-test-") as td:
        tmp = Path(td)
        # 1. Normal bare-metal-shaped flow: SV exits 0 after FINISH; QEMU stays
        #    up and is terminated by the supervisor with bounded cleanup.
        sv, qemu = make_pair(tmp, "normal_terminate",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(0.15)
            print("VCORE_FINISH code=0", flush=True)
            time.sleep(0.05)
            """,
            """
            import time
            print("QEMU_START", flush=True)
            time.sleep(30)
            """)
        cp, m, el, svlog, qlog, _ = run_sup(tmp, "normal_terminate", sv, qemu,
            require=[f"{tmp}/normal_terminate_logs/sv.log::VCORE_FINISH code=0"])
        check(cp.returncode == 0 and m.get("status") == "PASS" and
              m.get("reason") == "sv_exit_clean" and
              m.get("qemu_terminated_after_sv_exit") is True and
              m.get("sv_rc") == 0 and m.get("elapsed_s", 99) < 3.0,
              "normal_sv_exit_terminates_qemu", f"rc={cp.returncode} meta={m}")

        # 2. Normal Linux-shaped flow: QEMU exits 0 first, SV exits 0 after
        #    FINISH within grace; both natural exit -> PASS.
        sv, qemu = make_pair(tmp, "normal_both",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(0.25)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_GUEST_POWEROFF", flush=True)
            time.sleep(0.10)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "normal_both", sv, qemu,
            sv_action="wait",
            require=[f"{tmp}/normal_both_logs/sv.log::VCORE_FINISH code=0",
                     f"{tmp}/normal_both_logs/qemu.log::QEMU_GUEST_POWEROFF"],
            forbid=[f"{tmp}/normal_both_logs/sv.log::ERROR"])
        check(cp.returncode == 0 and m.get("status") == "PASS" and
              m.get("reason") == "both_exit_clean" and
              m.get("qemu_rc") == 0 and m.get("sv_rc") == 0,
              "normal_both_exit_clean", f"rc={cp.returncode} meta={m}")

        # 3. Guest early poweroff without FINISH: QEMU exits 0, SV hangs.
        #    Must return FAIL within bounded grace, preserve logs/meta.
        sv, qemu = make_pair(tmp, "early_guest",
            """
            import time
            print("SV_READY", flush=True)
            print("SV_WAITING_FOR_FINISH", flush=True)
            time.sleep(30)
            """,
            """
            import time
            print("GUEST_EARLY_POWEROFF", flush=True)
            time.sleep(0.10)
            """)
        cp, m, el, svlog, qlog, _ = run_sup(tmp, "early_guest", sv, qemu,
            timeout=5.0, grace=0.35, sv_action="wait",
            require=[f"{tmp}/early_guest_logs/sv.log::VCORE_FINISH code=0"])
        check(cp.returncode != 0 and m.get("status") == "FAIL" and
              m.get("reason") == "sv_hang_after_qemu_exit" and
              m.get("timeout_stage") == "exit_wait_sv" and
              m.get("qemu_rc") == 0 and m.get("sv_killed_after_qemu_exit") is True and
              el < 2.5 and "SV_WAITING_FOR_FINISH" in svlog.read_text() and
              "GUEST_EARLY_POWEROFF" in qlog.read_text(),
              "early_guest_poweroff_bounded_fail", f"rc={cp.returncode} el={el:.2f} meta={m}")

        # 4. SV early error: SV nonzero before QEMU exit -> QEMU killed, FAIL.
        sv, qemu = make_pair(tmp, "sv_error",
            """
            import time, sys
            print("SV_READY", flush=True)
            time.sleep(0.08)
            print("SV_EXPLICIT_FAIL", flush=True)
            sys.exit(7)
            """,
            """
            import time
            print("QEMU_START", flush=True)
            time.sleep(30)
            """)
        cp, m, el, svlog, _, _ = run_sup(tmp, "sv_error", sv, qemu,
            timeout=5.0, grace=0.3)
        check(cp.returncode != 0 and m.get("reason") == "sv_error" and
              m.get("sv_rc") == 7 and m.get("qemu_killed_on_abort") is True and
              el < 2.5 and "SV_EXPLICIT_FAIL" in svlog.read_text(),
              "sv_early_error_bounded_fail", f"rc={cp.returncode} el={el:.2f} meta={m}")

        # 5. QEMU hang + SV hang: overall timeout kills both own groups.
        sv, qemu = make_pair(tmp, "both_hang",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(30)
            """,
            """
            import time
            print("QEMU_HANG", flush=True)
            time.sleep(30)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "both_hang", sv, qemu,
            timeout=0.45, grace=0.25)
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "run" and
              m.get("sv_killed_on_abort") is True and m.get("qemu_killed_on_abort") is True and
              el < 2.5, "both_hang_overall_timeout", f"rc={cp.returncode} el={el:.2f} meta={m}")

        # 6. Missing required marker must fail even if both exit cleanly.
        sv, qemu = make_pair(tmp, "missing_marker",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(0.05)
            print("NO_FINISH_HERE", flush=True)
            """,
            """
            import time
            print("QEMU_DONE", flush=True)
            """)
        cp, m, _, _, _, _ = run_sup(tmp, "missing_marker", sv, qemu,
            sv_action="wait",
            require=[f"{tmp}/missing_marker_logs/sv.log::VCORE_FINISH code=0"])
        check(cp.returncode != 0 and m.get("reason") == "missing_required_marker",
              "missing_required_marker_fails", f"rc={cp.returncode} meta={m}")

        # 7. Forbidden error marker must fail.
        sv, qemu = make_pair(tmp, "forbidden",
            """
            import time
            print("SV_READY", flush=True)
            print("VCORE_FINISH code=0", flush=True)
            print("Kernel panic - not syncing", flush=True)
            """,
            """
            import time
            print("QEMU_DONE", flush=True)
            """)
        cp, m, _, _, _, _ = run_sup(tmp, "forbidden", sv, qemu,
            sv_action="wait",
            require=[f"{tmp}/forbidden_logs/sv.log::VCORE_FINISH code=0"],
            forbid=[f"{tmp}/forbidden_logs/sv.log::Kernel panic"])
        check(cp.returncode != 0 and m.get("reason") == "forbidden_marker",
              "forbidden_marker_fails", f"rc={cp.returncode} meta={m}")

        # 8. Parallel instance isolation + failed instance does not disturb a
        #    sibling, then immediate rerun after failure succeeds.  Uses real
        #    subprocess PIDs and separate log/shm dirs.
        sv_slow, qemu_slow = make_pair(tmp, "parallel_slow",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(1.0)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_SLOW", flush=True)
            time.sleep(30)
            """)
        # Start a valid slow instance in background.
        bg = subprocess.Popen([sys.executable, str(SUP), "--name", "parallel_slow",
              "--sv-cmd", sv_slow, "--sv-log", str(tmp / "parallel_slow_logs" / "sv.log"),
              "--sv-ready-marker", "SV_READY", "--ready-timeout", "2",
              "--qemu-cmd", qemu_slow, "--qemu-log", str(tmp / "parallel_slow_logs" / "qemu.log"),
              "--overall-timeout", "5", "--exit-grace", "1", "--terminate-grace", "0.3",
              "--meta-file", str(tmp / "parallel_slow_logs" / "meta.json"),
              "--require-text", f"{tmp}/parallel_slow_logs/sv.log::VCORE_FINISH code=0"],
              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        time.sleep(0.25)
        # Immediate failing early-exit instance while sibling is still running.
        sv_fail, qemu_fail = make_pair(tmp, "retry_fail",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(30)
            """,
            """
            import time
            print("QEMU_EARLY", flush=True)
            """)
        cp_fail, m_fail, el_fail, _, _, _ = run_sup(tmp, "retry_fail", sv_fail, qemu_fail,
            timeout=2.0, grace=0.25, sv_action="wait")
        sibling_alive = bg.poll() is None
        out_bg, _ = bg.communicate(timeout=5)
        m_slow = json.loads((tmp / "parallel_slow_logs" / "meta.json").read_text())
        # Immediate rerun of a valid instance using same script/name/log dir.
        sv_ok, qemu_ok = make_pair(tmp, "retry_ok",
            """
            print("SV_READY", flush=True)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_OK", flush=True)
            """)
        cp_ok, m_ok, _, _, _, _ = run_sup(tmp, "retry_ok", sv_ok, qemu_ok,
            sv_action="wait",
            require=[f"{tmp}/retry_ok_logs/sv.log::VCORE_FINISH code=0"])
        check(cp_fail.returncode != 0 and m_fail.get("reason") == "sv_hang_after_qemu_exit" and
              el_fail < 2.0,
              "parallel_failing_instance_bounded", f"meta={m_fail}")
        check(sibling_alive and bg.returncode == 0 and m_slow.get("status") == "PASS" and
              m_slow.get("reason") == "sv_exit_clean",
              "parallel_sibling_unaffected", f"alive={sibling_alive} rc={bg.returncode} out={out_bg[-200:]} meta={m_slow}")
        check(cp_ok.returncode == 0 and m_ok.get("status") == "PASS",
              "immediate_rerun_after_failure", f"rc={cp_ok.returncode} meta={m_ok}")

        # 9. CORE-R1-01: SV /bin/sh leader exits early (rc=7) leaving a
        #    background child in the saved PGID; kqueue aborts on sv_error and
        #    must sweep the orphaned child as well as the QEMU group.  A live
        #    parallel sibling instance must keep running and pass.
        child_pid_file = tmp / "leader_exit_child.pid"
        sv_sh = make_raw_script(tmp, "leader_exit_sv.sh",
            "#!/bin/sh\n"
            "echo SV_READY\n"
            "sleep 30 &\n"
            f"echo $! > {child_pid_file}\n"
            "exit 7\n")
        sv_parallel, qemu_parallel = make_pair(tmp, "leader_sibling",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(0.8)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_SIBLING", flush=True)
            time.sleep(30)
            """)
        bg = subprocess.Popen([sys.executable, str(SUP), "--name", "leader_sibling",
              "--sv-cmd", sv_parallel, "--sv-log", str(tmp / "leader_sibling_logs" / "sv.log"),
              "--sv-ready-marker", "SV_READY", "--ready-timeout", "2",
              "--qemu-cmd", qemu_parallel, "--qemu-log", str(tmp / "leader_sibling_logs" / "qemu.log"),
              "--overall-timeout", "5", "--exit-grace", "1", "--terminate-grace", "0.3",
              "--meta-file", str(tmp / "leader_sibling_logs" / "meta.json"),
              "--require-text", f"{tmp}/leader_sibling_logs/sv.log::VCORE_FINISH code=0"],
              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        time.sleep(0.2)
        sv_leader_q = str(tmp / "unused_qemu.py")
        q_sleep = make_raw_script(tmp, "leader_exit_qemu.py",
            "#!/usr/bin/env python3\nimport time\nprint('QEMU_START', flush=True)\ntime.sleep(30)\n")
        cp, m, el, _, _, _ = run_sup(tmp, "leader_exit_group", sv_sh, q_sleep,
            timeout=3.0, grace=0.3, terminate_grace=0.25, drain_ms=0)
        sibling_alive = bg.poll() is None
        out_bg, _ = bg.communicate(timeout=5)
        m_sib = json.loads((tmp / "leader_sibling_logs" / "meta.json").read_text())
        child_pid = int(child_pid_file.read_text().strip())
        child_live = proc_live(child_pid)
        sc = m.get("group_cleanup", {}).get("sv", {})
        check(cp.returncode != 0 and m.get("reason") == "sv_error" and
              m.get("sv_rc") == 7 and m.get("qemu_killed_on_abort") is True and
              sc.get("cleanup_ok") is True and sc.get("members_after") == [] and
              child_pid in sc.get("members_before", []) and not child_live and
              el < 2.5 and m.get("pgids", {}).get("sv") == m.get("pids", {}).get("sv"),
              "leader_exit_child_group_swept", f"rc={cp.returncode} el={el:.2f} child={child_pid} live={child_live} meta={m}")
        check(sibling_alive and bg.returncode == 0 and m_sib.get("status") == "PASS",
              "leader_exit_parallel_sibling_unaffected",
              f"alive={sibling_alive} rc={bg.returncode} out={out_bg[-160:]}")

        # 10. CORE-R1-01: leader and child both ignore SIGTERM.  Supervisor must
        #     wait its bounded TERM grace, escalate SIGKILL, verify empty PGID
        #     and return bounded failure without touching a parallel instance.
        ignore_pid_file = tmp / "ignore_term.pid"
        sv_ignore = make_raw_script(tmp, "ignore_term_sv.py",
            "#!/usr/bin/env python3\n"
            "import os, signal, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "print('SV_READY', flush=True)\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            f"    open({str(ignore_pid_file)!r}, 'w').write(str(os.getpid()) + '\\n')\n"
            "    while True: time.sleep(30)\n"
            f"open({str(ignore_pid_file)!r}, 'w').write(str(pid) + '\\n')\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN) if False else None\n"
            "while True: time.sleep(30)\n")
        q_ignore = make_raw_script(tmp, "ignore_term_qemu.py",
            "#!/usr/bin/env python3\nimport time\nprint('QEMU_IGN', flush=True)\ntime.sleep(30)\n")
        cp, m, el, _, _, _ = run_sup(tmp, "ignore_term_group", sv_ignore, q_ignore,
            timeout=0.25, grace=0.25, terminate_grace=0.25, drain_ms=0)
        child_pid = int(ignore_pid_file.read_text().strip())
        leader_pid = m.get("pids", {}).get("sv")
        sc = m.get("group_cleanup", {}).get("sv", {})
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "run" and sc.get("term_sent") is True and
              sc.get("sigkill_sent") is True and sc.get("cleanup_ok") is True and
              sc.get("members_after") == [] and
              not proc_live(child_pid) and not proc_live(leader_pid) and el < 2.5 and
              m.get("qemu_killed_on_abort") is True,
              "ignore_term_group_sigkill_cleanup", f"rc={cp.returncode} el={el:.2f} child={child_pid} meta={m}")

        # 11. CORE-R1-01: supervisor parent receives SIGTERM while leader +
        #     stubborn child are running; exception path must sweep both PGIDs.
        parent_pid_file = tmp / "parent_term.pid"
        sv_parent = make_raw_script(tmp, "parent_term_sv.py",
            "#!/usr/bin/env python3\n"
            "import os, signal, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "print('SV_READY', flush=True)\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            f"    open({str(parent_pid_file)!r}, 'w').write(str(os.getpid()) + '\\n')\n"
            "    while True: time.sleep(30)\n"
            "while True: time.sleep(30)\n")
        q_parent = make_raw_script(tmp, "parent_term_qemu.py",
            "#!/usr/bin/env python3\nimport time\ntime.sleep(30)\n")
        plog = tmp / "parent_term_logs"; plog.mkdir()
        pmeta = plog / "meta.json"
        pproc = subprocess.Popen([sys.executable, str(SUP), "--name", "parent_term",
              "--sv-cmd", sv_parent, "--sv-log", str(plog / "sv.log"),
              "--sv-ready-marker", "SV_READY", "--ready-timeout", "2",
              "--qemu-cmd", q_parent, "--qemu-log", str(plog / "qemu.log"),
              "--overall-timeout", "30", "--exit-grace", "1", "--terminate-grace", "0.25",
              "--drain-ms", "0", "--meta-file", str(pmeta)],
              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for _ in range(300):
            if parent_pid_file.exists():
                break
            time.sleep(0.01)
        pproc.terminate()
        try:
            pout, _ = pproc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pproc.kill(); pout, _ = pproc.communicate()
        pm = json.loads(pmeta.read_text()) if pmeta.exists() else {}
        pcpid = int(parent_pid_file.read_text().strip()) if parent_pid_file.exists() else -1
        psc = pm.get("group_cleanup", {}).get("sv", {})
        check(pproc.returncode != 0 and pm.get("reason") == "supervisor_signal" and
              psc.get("cleanup_ok") is True and psc.get("members_after") == [] and
              pcpid > 0 and not proc_live(pcpid) and
              not proc_live(pm.get("pids", {}).get("qemu")),
              "parent_signal_sweeps_groups", f"rc={pproc.returncode} out={pout} meta={pm}")

        # 12. CORE-R1-02: R1 reproduction - QEMU exits 0 immediately, SV sleeps
        #     0.6s, overall_timeout=0.2/gap=1.0 must NOT wait for SV or PASS.
        sv, qemu = make_pair(tmp, "deadline_qemu_first",
            """
            import time
            print("SV_READY", flush=True)
            time.sleep(0.6)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_EARLY_EXIT", flush=True)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "deadline_qemu_first", sv, qemu,
            timeout=0.2, grace=1.0, sv_action="wait", qemu_action="wait-sv", drain_ms=0)
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "exit_wait_sv" and
              el < 0.55, "deadline_qemu_first_capped_by_overall",
              f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 13. CORE-R1-02: SV exits 0 immediately, QEMU sleeps 0.6s, wait/grace
        #     1.0 must be capped by overall_timeout=0.2 and fail.
        sv, qemu = make_pair(tmp, "deadline_sv_first",
            """
            print("SV_READY", flush=True)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            print("QEMU_SLOW", flush=True)
            time.sleep(0.6)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "deadline_sv_first", sv, qemu,
            timeout=0.2, grace=1.0, sv_action="wait", qemu_action="wait-sv", drain_ms=0)
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "exit_wait_qemu" and
              el < 0.55, "deadline_sv_first_capped_by_overall",
              f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 14. CORE-R1-02: READY stage capped by overall deadline (ready-timeout
        #     2.0 > overall 0.2); QEMU must not even be launched as PASS.
        sv, qemu = make_pair(tmp, "deadline_ready",
            """
            import time
            time.sleep(0.6)
            print("SV_READY", flush=True)
            """,
            """
            print("QEMU_TRUE", flush=True)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "deadline_ready", sv, qemu,
            timeout=0.2, ready_timeout=2.0, grace=1.0, drain_ms=0)
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "ready" and
              m.get("qemu_rc") is None and m.get("qemu_killed_on_abort") is not True and
              el < 0.55, "deadline_ready_capped_by_overall",
              f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 15. CORE-R1-02 negative: READY timeout shorter than overall returns
        #     sv_ready_timeout, not a false PASS, and cleans up.
        sv, qemu = make_pair(tmp, "ready_timeout",
            """
            import time
            time.sleep(5)
            """,
            """
            print("QEMU_NEVER", flush=True)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "ready_timeout", sv, qemu,
            timeout=5.0, ready_timeout=0.25, grace=1.0, drain_ms=0)
        check(cp.returncode != 0 and m.get("reason") == "sv_ready_timeout" and
              m.get("timeout_stage") == "ready" and
              m.get("sv_killed_on_ready_timeout") is True and
              m.get("qemu_rc") is None and el < 0.9,
              "ready_timeout_own_deadline", f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 16. CORE-R1-02: drain must be capped by remaining overall budget.
        sv, qemu = make_pair(tmp, "deadline_drain",
            """
            print("SV_READY", flush=True)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            print("QEMU_OK", flush=True)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "deadline_drain", sv, qemu,
            timeout=0.5, grace=1.0, sv_action="wait", qemu_action="wait-sv",
            drain_ms=5000,
            require=[f"{tmp}/deadline_drain_logs/sv.log::VCORE_FINISH code=0"])
        # Own drain 5s and remaining overall budget ~0.45s: earlier cap wins,
        # so total remains bounded near overall_timeout (not 5s).
        check(cp.returncode == 0 and m.get("status") == "PASS" and
              m.get("reason") == "both_exit_clean" and 0.35 <= el < 0.8,
              "deadline_drain_capped", f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 17. CORE-R2-01 exact R2 reviewer reproduction: SV sleeps 0.098,
        #     QEMU exits immediately, overall=0.095, grace=1.0, no ready
        #     marker.  Exit observed at/after 0.095s must stay FAIL timeout.
        sv, qemu = make_pair(tmp, "r2_098",
            """
            import time
            time.sleep(0.098)
            """,
            """
            import time
            time.sleep(0.002)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "r2_098", sv, qemu,
            timeout=0.095, grace=1.0, sv_action="wait", qemu_action="wait-sv",
            ready_marker="", drain_ms=0)
        check(cp.returncode != 0 and m.get("reason") == "overall_timeout" and
              m.get("timeout_stage") == "exit_wait_sv" and el < 0.65,
              "r2_exact_095_deadline_race_fails", f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 18. CORE-R2-01 controlled scheduling delay (negative): pause the
        #     supervisor with SIGSTOP across the deadline; SV completes after
        #     deadline while supervisor is paused.  On resume the late exit
        #     rc=0 is recorded but result must remain timeout failure.
        sv, qemu = make_pair(tmp, "r2_pause",
            """
            import time
            time.sleep(0.6)
            """,
            """
            import time
            time.sleep(0.01)
            """)
        pargs, pmeta, psvlog, pqlog, _ = build_sup_args(
            tmp, "r2_pause", sv, qemu, timeout=0.4, grace=1.0,
            sv_action="wait", qemu_action="wait-sv", ready_marker="", drain_ms=0)
        pproc = subprocess.Popen(pargs, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
        time.sleep(0.20)
        pproc.send_signal(signal.SIGSTOP)
        time.sleep(0.60)  # SV exits 0 at ~0.6s, well after 0.4s deadline
        pproc.send_signal(signal.SIGCONT)
        try:
            pout, _ = pproc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pproc.kill(); pout, _ = pproc.communicate()
        pm = json.loads(pmeta.read_text()) if pmeta.exists() else {}
        check(pproc.returncode != 0 and pm.get("reason") == "overall_timeout" and
              pm.get("timeout_stage") == "exit_wait_sv" and
              pm.get("post_deadline_exit", {}).get("sv", {}).get("rc") == 0,
              "r2_controlled_schedule_pause_fails", f"rc={pproc.returncode} out={pout} meta={pm}")

        # 19. CORE-R2-01 controlled scheduling delay for READY stage: SV prints
        #     READY after deadline while supervisor is paused; resume must not
        #     accept late READY as success.
        sv, qemu = make_pair(tmp, "r2_ready_pause",
            """
            import time
            time.sleep(0.25)
            print("SV_READY", flush=True)
            time.sleep(0.05)
            """,
            """
            import time
            time.sleep(0.02)
            """)
        pargs, pmeta, psvlog, pqlog, _ = build_sup_args(
            tmp, "r2_ready_pause", sv, qemu, timeout=0.15, ready_timeout=2.0,
            grace=1.0, sv_action="wait", qemu_action="wait-sv", drain_ms=0)
        pproc = subprocess.Popen(pargs, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True)
        time.sleep(0.04)
        pproc.send_signal(signal.SIGSTOP)
        time.sleep(0.30)  # READY printed at 0.25s > 0.15s overall deadline
        pproc.send_signal(signal.SIGCONT)
        try:
            pout, _ = pproc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pproc.kill(); pout, _ = pproc.communicate()
        pm = json.loads(pmeta.read_text()) if pmeta.exists() else {}
        check(pproc.returncode != 0 and pm.get("reason") == "overall_timeout" and
              pm.get("timeout_stage") == "ready" and
              pm.get("qemu_rc") is None,
              "r2_ready_pause_late_ready_fails", f"rc={pproc.returncode} out={pout} meta={pm}")

        # 20. CORE-R2-01 before-deadline normal-exit control (QEMU first):
        #     both exits observed before budget must still PASS.
        sv, qemu = make_pair(tmp, "before_deadline_qemu_first",
            """
            import time
            time.sleep(0.08)
            print("VCORE_FINISH code=0", flush=True)
            """,
            """
            import time
            time.sleep(0.02)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "before_deadline_qemu_first", sv, qemu,
            timeout=0.5, grace=1.0, sv_action="wait", qemu_action="wait-sv",
            ready_marker="", drain_ms=0)
        check(cp.returncode == 0 and m.get("status") == "PASS" and
              m.get("reason") == "both_exit_clean" and el < 0.4,
              "before_deadline_qemu_first_normal", f"rc={cp.returncode} el={el:.3f} meta={m}")

        # 21. CORE-R2-01 before-deadline normal-exit control (SV first): both
        #     exits observed before budget must still PASS.
        sv, qemu = make_pair(tmp, "before_deadline_sv_first",
            """
            import time
            time.sleep(0.02)
            """,
            """
            import time
            time.sleep(0.08)
            """)
        cp, m, el, _, _, _ = run_sup(tmp, "before_deadline_sv_first", sv, qemu,
            timeout=0.5, grace=1.0, sv_action="wait", qemu_action="wait-sv",
            ready_marker="", drain_ms=0)
        check(cp.returncode == 0 and m.get("status") == "PASS" and
              m.get("reason") == "both_exit_clean" and el < 0.4,
              "before_deadline_sv_first_normal", f"rc={cp.returncode} el={el:.3f} meta={m}")

    print(f"SIM_SUPERVISOR_TEST: {'PASS' if not errors else 'FAIL'} checks={len(checks)} errors={len(errors)}")
    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Strict UART log validator for Linux DMA test cases (DMA-08)."""
import argparse
import re
import sys

FATAL_RE = re.compile(
    r"(\bOops\b|BUG:|Kernel panic|general protection fault|"
    r"Unable to handle kernel|Call Trace|WARNING:|"
    r"\[VCORE_LINUX_INIT\] FAIL|"
    r"\[VCORE_LINUX_INIT\] dmatest wait timeout|"
    r"dmatest: .*timed out|"
    r"VCORE_DMA_TEST: FAIL|"
    r"VCORE_DMA_TEST: .* wait timeout|"
    r"VCORE_DMA_TEST: .* timed out|"
    r"VCORE_DMA_TEST: .*timeout unexpectedly|"
    r"VCORE_DMA_TEST: .*workers already acted|"
    r"VCORE_DMA_TEST: .*unresolved concurrent timeout|"
    r"VCORE_DMA_TEST: .*timeout-release race|"
    r"VCORE_DMA_TEST: .*after stop|"
    r"VCORE_DMA_TEST: .*not claimed|"
    r"VCORE_DMA_TEST: .*preconditions failed|"
    r"KernelAddressSanitizer:|BUG: KASAN|DEBUG_LOCKS_WARN_ON|"
    r"possible circular locking|sleeping function called from invalid context|"
    r"BUG: sleeping function|DMA-API: device driver|"
    r"INFO: task .* blocked for more than|"
    r"rcu_preempt detected stalls|RCU Stall|BUG: soft lockup|"
    r"rcu: INFO: rcu_\w+ self-detected stall on CPU|"
    r"rcu: INFO: rcu_\w+ detected stalls on CPUs|"
    r"rcu_\w+ self-detected stall on CPU|"
    r"watchdog: BUG: soft lockup|hung_task|"
    r"quiesce: barrier timeout|quiesce: barrier error)"
)


def parse_threads(items):
    out = []
    for item in items:
        if ":" not in item:
            raise SystemExit(f"bad --thread {item!r}, expected name:iters")
        name, n = item.rsplit(":", 1)
        out.append((name, int(n)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("--mode", choices=["dmatest", "provider", "probe-fail",
                                       "selftest-fail-reprobe"],
                    default="dmatest")
    ap.add_argument("--thread", action="append", default=[])
    ap.add_argument("--expect-scenario", type=int, default=None,
                    help="expected VCORE_DMA_TEST scenario for provider mode")
    ap.add_argument("--expect-injection", type=int, default=0,
                    help="expected R2-01 INTR_TEST injection count during selftest")
    ap.add_argument("--profile",
                    choices=["release", "debug", "debug-kasan", "debug-lockdep",
                             "kasan", "lockdep"],
                    default="release",
                    help="kernel profile: release, combined debug, or split KDMA-15 debug-kasan/debug-lockdep")
    ap.add_argument("--require-snapshots", action="store_true",
                    help="require before/after init snapshot lines (new KDMA-14/15 logs)")
    ap.add_argument("--expect-cpus", type=int, default=1,
                    help="expected online vCPU count (1/2/4)")
    ap.add_argument("--expect-xcore-rounds", type=int, default=None,
                    help="expected XCORE/XTERM scenario 5/6 round count")
    args = ap.parse_args()
    profile = {"kasan": "debug-kasan", "lockdep": "debug-lockdep"}.get(args.profile, args.profile)
    require_snaps = args.require_snapshots or profile in ("debug", "debug-kasan", "debug-lockdep")
    threads = parse_threads(args.thread)
    text = open(args.log, encoding="utf-8", errors="replace").read()
    lines = text.splitlines()
    errors = []

    def has(pat, flags=0):
        return re.search(pat, text, flags) is not None

    if not has(r"^\[VCORE_LINUX_INIT\] PASS$", re.M):
        errors.append("missing [VCORE_LINUX_INIT] PASS")
    drains = re.findall(
        r"^\[VCORE_LINUX_INIT\] uart_drain stdout_isatty=(\d+) fd1_tcdrain=(-?\d+) errno=(\d+) tty_fd=(-?\d+) tty_tcdrain=(-?\d+) errno=(\d+)$",
        text, re.M)
    if len(drains) != 1:
        errors.append(f"uart_drain marker count {len(drains)} != 1")
    else:
        is_tty, fd1_rc, _fd1_err, tty_fd, tty_rc, _tty_err = map(int, drains[0])
        if is_tty != 1:
            errors.append(f"stdout not a tty in uart_drain (isatty={is_tty})")
        if fd1_rc != 0 and tty_rc != 0:
            errors.append(f"tcdrain failed on both stdout({fd1_rc}) and ttyAMA0({tty_rc}, fd={tty_fd})")
    if args.mode in ("dmatest", "provider") and not has(r"latency_stats:"):
        errors.append("missing latency_stats line")

    def parse_cpu_list(value):
        total = 0
        try:
            for part in value.split(","):
                if "-" in part:
                    a, b = part.split("-", 1)
                    total += int(b) - int(a) + 1
                else:
                    total += 1
        except ValueError:
            return -1
        return total

    # CPU snapshot and SMP boot evidence (KDMA-14/15)
    cpu_snaps = re.findall(
        r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) cpu_online=(\S+) cpu_count=(\d+)", text)
    cpu_phase = {}
    for ph, online, cnt in cpu_snaps:
        if ph in cpu_phase:
            errors.append(f"duplicate cpu snapshot phase={ph}")
        cpu_phase[ph] = (online, int(cnt))
    for ph in ("before", "after"):
        if ph not in cpu_phase:
            if require_snaps:
                errors.append(f"missing cpu snapshot phase={ph}")
        else:
            online, cnt = cpu_phase[ph]
            if args.expect_cpus < 1:
                errors.append(f"invalid --expect-cpus {args.expect_cpus}")
            else:
                if cnt != args.expect_cpus:
                    errors.append(f"cpu snapshot phase={ph} count={cnt} != expected {args.expect_cpus}")
                if parse_cpu_list(online) != args.expect_cpus:
                    errors.append(f"cpu snapshot phase={ph} online={online!r} count mismatch")
    m = re.search(r"smp: Brought up \d+ nodes?, (\d+) CPUs?", text)
    if not m:
        errors.append("missing smp: Brought up ... CPUs line")
    elif int(m.group(1)) != args.expect_cpus:
        errors.append(f"smp brought up {m.group(1)} CPUs != expected {args.expect_cpus}")
    m = re.search(r"SMP: Total of (\d+) processors activated\.", text)
    if not m:
        errors.append("missing SMP: Total of ... processors activated line")
    elif int(m.group(1)) != args.expect_cpus:
        errors.append(f"SMP activated {m.group(1)} processors != expected {args.expect_cpus}")
    secondary = len(re.findall(r"CPU\d+: Booted secondary processor", text))
    if secondary != max(0, args.expect_cpus - 1):
        errors.append(f"secondary boot lines {secondary} != {max(0, args.expect_cpus - 1)}")

    # Debug detector snapshots (KDMA-15); parsed always, enforced only for debug profile.
    def phase_map(regex):
        res = {}
        for m in re.finditer(regex, text, re.M):
            ph = m.group(1)
            if ph in res:
                errors.append(f"duplicate snapshot regex phase={ph}: {regex}")
            res[ph] = m.groups()[1:]
        return res

    kas_snaps = phase_map(r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) kasan_symbols_present=(-?\d+)")
    lock_snaps = phase_map(r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) lockdep_present=(\d+) debug_locks=(-?\d+) lockdep_bytes=(\d+)")
    dma_snaps = phase_map(r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) dma_debug_present=(\d+) dma_api_disabled=(\S+) dma_error_count=(\S+) dma_nr_total_entries=(\S+) dma_num_free_entries=(\S+) dma_min_free_entries=(\S+) dma_driver_filter=(\S+)")
    irq_snaps = phase_map(r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) irq_vcore_found=(\d+) irq_vcore_num=(-?\d+) irq_vcore_total=(\d+) irq_vcore_percpu=(\S+)")
    uname_snaps = phase_map(r"\[VCORE_LINUX_INIT\] SNAP phase=(\w+) uname_sysname=(\S+) uname_release=(\S+)")
    for ph in ("before", "after"):
        for name, smap in (("kasan", kas_snaps), ("lockdep", lock_snaps),
                           ("dma_debug", dma_snaps), ("irq", irq_snaps), ("uname", uname_snaps)):
            if ph not in smap and require_snaps:
                errors.append(f"missing {name} snapshot phase={ph}")
    if profile in ("debug", "debug-kasan", "debug-lockdep"):
        want_kasan = profile in ("debug", "debug-kasan")
        want_lock = profile in ("debug", "debug-lockdep")
        if want_kasan:
            if not has(r"KernelAddressSanitizer initialized \(generic\)"):
                errors.append(f"{profile} profile missing KASAN generic init message")
        if want_lock:
            if not has(r"Lock dependency validator: Copyright"):
                errors.append(f"{profile} profile missing lockdep startup message")
            if not has(r"DMA-API: debugging enabled by kernel config"):
                errors.append(f"{profile} profile missing DMA-API debugging enabled message")
        for ph in ("before", "after"):
            ks = kas_snaps.get(ph)
            ls = lock_snaps.get(ph)
            ds = dma_snaps.get(ph)
            us = uname_snaps.get(ph)
            if want_kasan:
                if not ks or int(ks[0]) != 1:
                    errors.append(f"{profile} profile kasan_symbols_present != 1 at phase={ph}")
            else:
                if ks and int(ks[0]) != 0:
                    errors.append(f"{profile} profile unexpected kasan_symbols_present={ks[0]} at phase={ph}")
            if want_lock:
                if not ls:
                    errors.append(f"{profile} profile missing lockdep snapshot at phase={ph}")
                else:
                    present, debug_locks, lbytes = ls
                    if int(present) != 1:
                        errors.append(f"{profile} profile lockdep_present != 1 at phase={ph}")
                    if int(debug_locks) != 1:
                        errors.append(f"{profile} profile debug_locks={debug_locks} != 1 at phase={ph}")
                    if int(lbytes) <= 0:
                        errors.append(f"{profile} profile lockdep_stats empty at phase={ph}")
                if not ds:
                    errors.append(f"{profile} profile missing dma_debug snapshot at phase={ph}")
                else:
                    present, disabled, errcnt, total, freec, minc, filt = ds
                    if int(present) != 1:
                        errors.append(f"{profile} profile dma_debug_present != 1 at phase={ph}")
                    if disabled not in ("N", "0"):
                        errors.append(f"{profile} profile dma-api disabled={disabled!r} at phase={ph}")
                    if errcnt != "0":
                        errors.append(f"{profile} profile dma-api error_count={errcnt} != 0 at phase={ph}")
                    if filt != "empty":
                        errors.append(f"{profile} profile dma-api driver_filter={filt!r} not empty (expected successful empty read token)")
                    try:
                        it, ifree, imin = int(total), int(freec), int(minc)
                        if it <= 0 or ifree < 0 or imin < 0 or ifree > it or imin > it:
                            errors.append(f"{profile} profile dma-api counts invalid at phase={ph}: total={it} free={ifree} min={imin}")
                    except ValueError:
                        errors.append(f"{profile} profile dma-api counts non-numeric/missing/empty at phase={ph}: total={total!r} free={freec!r} min={minc!r}")
            else:
                if ls and int(ls[0]) != 0:
                    errors.append(f"{profile} profile unexpected lockdep_present={ls[0]} at phase={ph}")
                if ds and int(ds[0]) != 0:
                    errors.append(f"{profile} profile unexpected dma_debug_present={ds[0]} at phase={ph}")
            if not us or "-kdma15" not in us[1]:
                errors.append(f"{profile} profile uname_release lacks -kdma15 at phase={ph}: {us}")
    for m in FATAL_RE.finditer(text):
        errors.append(f"fatal marker: {m.group(0)}")

    if args.mode in ("dmatest", "provider"):
        if has(r"probe: self-test failed") or has(r"VCORE_DMA_SELFTEST: FAIL") or has(r"VCORE_DMA_SELFTEST: .*timeout"):
            errors.append("unexpected selftest failure marker")

    def line_count(sub):
        return sum(line.count(sub) for line in lines)

    def line_ts(line):
        # Kernel printk can interleave with init's tty writes (e.g. a
        # "[VCORE_LINUX_INIT] finit_module ..." prefix before the timestamped
        # probe line); accept a timestamp anywhere in the physical UART line.
        m = re.search(r"\[\s*([0-9]+\.[0-9]+)\]", line)
        return float(m.group(1)) if m else None


    def validate_xcore_round_line(line, expect_cpus, all_cookies=None,
                                  orders4=None, require_round=None):
        kv = dict(re.findall(r"(\w+)=([^\s]+)", line))
        try:
            rn = int(kv["round"])
            if require_round is not None and rn != require_round:
                errors.append(f"XCORE round={rn} != required round {require_round}")
            cpus = int(kv["cpus"])
            s0, s1 = int(kv["submit_cpu0"]), int(kv["submit_cpu1"])
            ic = int(kv["irq_cpu"])
            tc = int(kv["term_cpu"])
            a0, a1 = int(kv["actual_submit0"]), int(kv["actual_submit1"])
            cb_cpu0, cb_cpu1 = int(kv["cb_cpu0"]), int(kv["cb_cpu1"])
            cb0c, cb1c = int(kv["cb0"]), int(kv["cb1"])
            ck0, ck1 = int(kv["cookie0"]), int(kv["cookie1"])
            if cpus != expect_cpus:
                errors.append(f"XCORE round={rn} cpus={cpus} != {expect_cpus}")
            if a0 != s0 or a1 != s1:
                errors.append(f"XCORE round={rn} actual submit CPU mismatch {a0}/{a1} vs {s0}/{s1}")
            if s0 == ic or s1 == ic:
                errors.append(f"XCORE round={rn} submit CPU equals IRQ CPU {s0}/{s1}/{ic}")
            if cpus == 2:
                if s0 != s1:
                    errors.append(f"XCORE round={rn} 2-cpu submit CPUs must share CPU {s0}/{s1}")
                if {s0, ic} != {0, 1}:
                    errors.append(f"XCORE round={rn} 2-cpu submit/IRQ CPUs {s0}/{ic} not complementary")
            elif cpus == 4:
                if s0 == s1 or {s0, s1} != {0, 1}:
                    errors.append(f"XCORE round={rn} 4-cpu submit CPUs {s0}/{s1} not 0/1 pair")
                if ic != 2:
                    errors.append(f"XCORE round={rn} 4-cpu IRQ CPU {ic} != 2")
                if tc != 3:
                    errors.append(f"XCORE round={rn} 4-cpu terminate CPU {tc} != 3")
                if orders4 is not None:
                    orders4.add((s0, s1))
            else:
                errors.append(f"XCORE round={rn} unsupported cpus={cpus}")
            if kv.get("second_before_first_done") != "1":
                errors.append(f"XCORE round={rn} second submit not before first completion")
            if kv.get("submit_err0") != "0" or kv.get("submit_err1") != "0":
                errors.append(f"XCORE round={rn} submit error")
            if kv.get("timed_out0") != "0" or kv.get("timed_out1") != "0":
                errors.append(f"XCORE round={rn} callback timeout")
            if cb0c != 1 or cb1c != 1:
                errors.append(f"XCORE round={rn} cb counts {cb0c}/{cb1c}")
            if not (0 <= cb_cpu0 < cpus) or not (0 <= cb_cpu1 < cpus):
                errors.append(f"XCORE round={rn} callback CPU invalid/offline {cb_cpu0}/{cb_cpu1} cpus={cpus}")
            if kv.get("second_submit_active_match") != "1":
                errors.append(f"XCORE round={rn} missing trace proof that second submit saw active cookie")
            if int(kv.get("trace_second_active_cookie", "-1")) != ck0:
                errors.append(f"XCORE round={rn} trace active cookie {kv.get('trace_second_active_cookie')} != first cookie {ck0}")
            if kv.get("trace_sqd0") != "1" or kv.get("trace_sqd1") != "1":
                errors.append(f"XCORE round={rn} missing S/Q/D cookie chain trace ({kv.get('trace_sqd0')}/{kv.get('trace_sqd1')})")
            if kv.get("status0") != "COMPLETE" or kv.get("status1") != "COMPLETE":
                errors.append(f"XCORE round={rn} status not COMPLETE")
            if kv.get("data0") != "ok" or kv.get("data1") != "ok":
                errors.append(f"XCORE round={rn} data check failed")
            if ck0 <= 0 or ck1 <= 0 or ck0 == ck1:
                errors.append(f"XCORE round={rn} cookies invalid {ck0}/{ck1}")
            if ck0 > 0 and ck1 > 0 and all_cookies is not None:
                if ck0 in all_cookies or ck1 in all_cookies:
                    errors.append(f"XCORE round={rn} duplicate cookie across rounds {ck0}/{ck1}")
                all_cookies.update((ck0, ck1))
            if kv.get("irq_affinity_ok") != "1":
                errors.append(f"XCORE round={rn} IRQ affinity not effective")
            am = kv.get("irq_aff_method")
            apr = int(kv.get("irq_aff_proc_rc", "0"))
            if am == "proc":
                if apr != 0:
                    errors.append(f"XCORE round={rn} proc affinity method with rc={apr}")
            elif am == "force":
                if apr == 0:
                    errors.append(f"XCORE round={rn} force affinity method but proc rc=0")
            else:
                errors.append(f"XCORE round={rn} invalid affinity method {am!r}")
            if int(kv.get("irq_delta_target", "0")) < 1:
                errors.append(f"XCORE round={rn} IRQ target CPU delta < 1")
            if int(kv.get("irq_delta_other", "1")) != 0:
                errors.append(f"XCORE round={rn} IRQ delta on non-target CPU")
            tdelta = int(kv.get("irq_delta_target", "0"))
            odelta = int(kv.get("irq_delta_other", "1"))
            totd = int(kv.get("irq_delta_total", "0"))
            if totd != tdelta + odelta:
                errors.append(f"XCORE round={rn} IRQ total delta {totd} != target {tdelta} + other {odelta}")
            for devkey in ("dev_start_delta", "dev_submit_delta", "dev_issue_delta", "dev_active_irq_delta"):
                if int(kv.get(devkey, "-1")) != 2:
                    errors.append(f"XCORE round={rn} {devkey}={kv.get(devkey)} != 2")
            vd = int(kv.get("dev_valid_irq_delta", "-1"))
            ed = int(kv.get("dev_empty_irq_delta", "-1"))
            ad = int(kv.get("dev_active_irq_delta", "-1"))
            if vd < 0 or ed < 0 or ad < 0 or vd + ed != totd:
                errors.append(f"XCORE round={rn} device valid/empty IRQ delta {vd}+{ed} != /proc total {totd}")
            if ad > vd:
                errors.append(f"XCORE round={rn} active IRQ delta {ad} > valid IRQ delta {vd}")
            if vd != 2 or ad != 2:
                errors.append(f"XCORE round={rn} ordinary double-copy requires dev_valid=dev_active=2 (got {vd}/{ad})")
            return {"round": rn, "cpus": cpus, "s0": s0, "s1": s1,
                    "ic": ic, "tc": tc, "ck0": ck0, "ck1": ck1}
        except (KeyError, ValueError) as exc:
            errors.append(f"XCORE round line malformed: {line} ({exc})")
            return None

    if args.mode == "dmatest":
        if not re.search(r"finit_module /vcore_dma\.ko .* ret=0 ", text):
            errors.append("vcore_dma module load not successful")
        if not has(r"VCORE_DMA_SELFTEST: PASS"):
            errors.append("missing selftest PASS")
        if not has(r"VCORE_DMA_SELFTEST: error-path PASS"):
            errors.append("missing selftest error-path PASS")
        if not has(r"registered dmaengine device dma0"):
            errors.append("missing dmaengine device registration")
        if not re.search(r"finit_module /dmatest\.ko .* ret=0 ", text):
            errors.append("dmatest module load not successful")
        if not has(r"dmatest finished \(run=N\)"):
            errors.append("missing dmatest finished (run=N)")
        if args.expect_injection < 0:
            errors.append("negative --expect-injection")
        if args.expect_injection > 0:
            n = args.expect_injection
            pre_loads = re.findall(
                r"finit_module /pre\.ko params=\"([^\"]*)\" ret=(-?\d+)", text)
            if len(pre_loads) != 1:
                errors.append(f"pre.ko load lines {pre_loads} != one")
            else:
                pparams, pret = pre_loads[0]
                if int(pret) != 0:
                    errors.append(f"pre.ko load ret={pret} != 0")
                if f"count={n}" not in pparams.split():
                    errors.append(f"pre.ko params {pparams!r} missing count={n}")
            sched = re.findall(r"VCORE_IRQ_INJECT: schedule .* count=(\d+)", text)
            if len(sched) != 1 or int(sched[0]) != n:
                errors.append(f"inject schedule lines {sched} != count {n}")
            writes = re.findall(
                r"VCORE_IRQ_INJECT: write #(\d+) INTR_TEST=([0-9a-fA-F]+)", text)
            if len(writes) != n:
                errors.append(f"inject write count {len(writes)} != expected {n}")
            nums = sorted(int(x[0]) for x in writes)
            if nums != list(range(1, n + 1)):
                errors.append(f"inject write sequence {nums} != 1..{n}")
            for num, mask_s in writes:
                if (int(mask_s, 16) & 0x7) == 0:
                    errors.append(f"inject write #{num} mask={mask_s} has no nonterminal bits")
            copy_ts = None
            pass_ts = None
            for line in lines:
                if "VCORE_DMA_SELFTEST: copy src_dma=" in line:
                    copy_ts = line_ts(line)
                if "VCORE_DMA_SELFTEST: PASS" in line:
                    pass_ts = line_ts(line)
            if copy_ts is None or pass_ts is None:
                errors.append("missing selftest copy/PASS timestamps for injection stage")
            else:
                for line in lines:
                    if "VCORE_IRQ_INJECT: write #" in line:
                        wts = line_ts(line)
                        if wts is None or not (copy_ts < wts < pass_ts):
                            errors.append(
                                f"inject write timestamp {wts} not between copy {copy_ts} and selftest PASS {pass_ts}")
            nt = re.search(r"latency_stats: .*nonterminal_irq_count=(\d+)", text)
            if not nt:
                errors.append("missing nonterminal_irq_count in latency_stats")
            elif int(nt.group(1)) < n:
                errors.append(f"nonterminal_irq_count={nt.group(1)} < injected {n}")
            else:
                print(f"INJECTION EVIDENCE: writes={n} nonterminal_irq_count={nt.group(1)} "
                      f"copy_ts={copy_ts} pass_ts={pass_ts}")
        if not threads:
            errors.append("no expected --thread supplied for dmatest mode")
        # Added/Started thread counts must match expectation.
        am = re.search(r"dmatest: Added (\d+) threads using dma0chan0", text)
        sm = re.search(r"dmatest: Started (\d+) threads using dma0chan0", text)
        if not am or int(am.group(1)) != len(threads):
            errors.append(f"Added thread count mismatch: {am.group(0) if am else 'missing'}")
        if not sm or int(sm.group(1)) != len(threads):
            errors.append(f"Started thread count mismatch: {sm.group(0) if sm else 'missing'}")
        expected_names = {name for name, _ in threads}
        found_summary_names = set()
        for m in re.finditer(r"dmatest: (dma\S+): summary (\d+) tests, (\d+) failures", text):
            found_summary_names.add(m.group(1))
        for name, iters in threads:
            sums = re.findall(
                rf"dmatest: {re.escape(name)}: summary (\d+) tests, (\d+) failures", text)
            if len(sums) != 1:
                errors.append(f"{name}: summary count {len(sums)} != 1")
                continue
            tests, fails = map(int, sums[0])
            if tests != iters:
                errors.append(f"{name}: tests {tests} != expected {iters}")
            if fails != 0:
                errors.append(f"{name}: failures {fails} != 0")
            results = re.findall(
                rf"dmatest: {re.escape(name)}: result #(\d+): '([^']*)'", text)
            if len(results) != iters:
                errors.append(f"{name}: result lines {len(results)} != {iters}")
            bad = [(n, r) for n, r in results if r != "test passed"]
            if bad:
                errors.append(f"{name}: non-passed results {bad}")
            # Result numbers should cover 1..iters without duplicates.
            nums = sorted(int(n) for n, _ in results)
            if nums != list(range(1, iters + 1)):
                errors.append(f"{name}: result numbers {nums} != 1..{iters}")
        extra = found_summary_names - expected_names
        if extra:
            errors.append(f"unexpected thread summaries: {sorted(extra)}")
        if not has(r"vcore-opentitan-dma e000000\.vcore_dma: registered dmaengine"):
            errors.append("missing probe registration line")

    elif args.mode == "provider":
        if args.expect_scenario is None:
            errors.append("provider mode requires --expect-scenario")
        if not re.search(r"finit_module /vcore_dma\.ko .* ret=0 ", text):
            errors.append("vcore_dma module load not successful")
        if not has(r"VCORE_DMA_SELFTEST: PASS"):
            errors.append("missing selftest PASS")
        if not has(r"registered dmaengine device dma0"):
            errors.append("missing dmaengine device registration")
        if has(r"VCORE_DMA_TEST: FAIL"):
            errors.append("provider test reported FAIL")
        if args.expect_scenario is not None:
            exp = args.expect_scenario
            starts = re.findall(r"VCORE_DMA_TEST: start scenario=(\d+)", text)
            passes = re.findall(r"VCORE_DMA_TEST: PASS scenario=(\d+)", text)
            loads = re.findall(
                r"finit_module /vcore_dma_test\.ko params=\"([^\"]*)\" ret=(-?\d+)", text)
            if len(starts) != 1:
                errors.append(f"start scenario lines {starts} != one")
            elif int(starts[0]) != exp:
                errors.append(f"start scenario {starts[0]} != expected {exp}")
            if len(passes) != 1:
                errors.append(f"PASS scenario lines {passes} != one")
            elif int(passes[0]) != exp:
                errors.append(f"PASS scenario {passes[0]} != expected {exp}")
            if len(loads) != 1:
                errors.append(f"test module load lines {loads} != one")
            else:
                params, ret = loads[0]
                if int(ret) != 0:
                    errors.append(f"test module load ret={ret} != 0")
                toks = params.split()
                if f"scenario={exp}" not in toks:
                    errors.append(f"test module load params={params!r} missing scenario={exp}")
                if any(t.startswith("scenario=") and t != f"scenario={exp}" for t in toks):
                    errors.append(f"test module load params={params!r} has wrong scenario")
            required = {
                0: {
                    "VCORE_DMA_TEST: basic memcpy PASS": 3,
                    "VCORE_DMA_TEST: error ordinary callback -> DMA_ERROR PASS": 1,
                    "VCORE_DMA_TEST: error callback_result result=3 + DMA_ERROR PASS": 1,
                    "VCORE_DMA_TEST: error polled -> DMA_ERROR PASS": 1,
                    "VCORE_DMA_TEST: post-error next copy PASS": 1,
                    "VCORE_DMA_TEST: range boundaries PASS": 1,
                    "VCORE_DMA_TEST: unmap completed descriptor PASS": 1,
                    "VCORE_DMA_TEST: unmap unsubmitted desc_free PASS": 1,
                    "VCORE_DMA_TEST: unmap canceled descriptor PASS": 1,
                    "VCORE_DMA_TEST: mapping failure to_cnt cleanup PASS": 1,
                    "VCORE_DMA_TEST: rejected submit cleanup + unmap PASS": 1,
                    "VCORE_DMA_TEST: dependency chain PASS": 1,
                    "VCORE_DMA_TEST: unacked descriptor retention + ack PASS": 1,
                    "VCORE_DMA_TEST: nonterminal IRQ ignored PASS": 1,
                    "VCORE_DMA_TEST: late/duplicate IRQ isolation PASS": 1,
                    "VCORE_DMA_TEST: in-flight terminate + immediate reuse PASS": 1,
                    "VCORE_DMA_TEST: active/issued/submitted cancel order PASS": 1,
                    "VCORE_DMA_TEST: cookie wrap cancel order PASS": 1,
                },
                1: {
                    "VCORE_DMA_TEST: idle unbind/rebind copy PASS": 1,
                    "VCORE_DMA_TEST: held-channel unbind/rebind copy PASS": 1,
                    "VCORE_DMA_TEST: inflight unbind/rebind copy PASS": 1,
                    "VCORE_DMA_TEST: unbind/rebind lifecycle PASS": 1,
                },
                2: {
                    "VCORE_DMA_TEST: done-pending unbind PASS": 1,
                    "VCORE_DMA_TEST: error-pending unbind PASS": 1,
                    "VCORE_DMA_TEST: busy unbind + INTR_TEST injector PASS": 1,
                    "VCORE_DMA_TEST: IRQ pending/busy lifecycle PASS": 1,
                },
                3: {
                    "VCORE_DMA_TEST: concurrent release/unbind drain PASS": 1,
                    "VCORE_DMA_TEST: concurrent release/unbind lifecycle PASS": 1,
                },
                4: {
                    "VCORE_DMA_TEST: concurrent pre-submit failure cleanup PASS": 1,
                    "VCORE_DMA_TEST: concurrent wait-timeout cancellation cleanup PASS": 1,
                    "VCORE_DMA_TEST: concurrent second-thread-create failure cleanup PASS": 1,
                    "VCORE_DMA_TEST: concurrent timeout-release handoff PASS": 1,
                    "VCORE_DMA_TEST: concurrent failure-cleanup suite PASS": 1,
                },
                5: {
                    "VCORE_DMA_TEST: XCORE SUMMARY PASS": 1,
                },
                6: {
                    "VCORE_DMA_TEST: XTERM SUMMARY PASS": 1,
                    "VCORE_DMA_TEST: XTERM negative delayed-old-callback detected PASS": 1,
                    "VCORE_DMA_TEST: XTERM negative late-write detected PASS": 1,
                },
                7: {
                    "VCORE_DMA_TEST: LIFECYCLE FAULT callback-timeout cleanup PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail-suite PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail recovery round PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT terminate-timeout cleanup PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT reuse-timeout cleanup PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT thread-create-failure cleanup PASS": 1,
                    "VCORE_DMA_TEST: LIFECYCLE FAULT SUITE PASS": 1,
                },
            }.get(exp)
            if required is None:
                errors.append(f"no required markers defined for scenario {exp}")
            else:
                for marker, want in required.items():
                    got = line_count(marker)
                    if got != want:
                        errors.append(f"core subitem count {got} != {want}: {marker}")
            if exp == 7:
                # Detailed fault records must be unique and consistent with PASS.
                cb_lines = [l for l in lines if "XCORE FAULT callback-timeout " in l]
                if len(cb_lines) != 1:
                    errors.append(f"scenario7 callback-timeout detail lines {len(cb_lines)} != 1")
                else:
                    kv = dict(re.findall(r"(\w+)=([^\s]+)", cb_lines[0]))
                    try:
                        t0, t1 = int(kv["timed_out0"]), int(kv["timed_out1"])
                        if t0 < 0 or t1 < 0 or t0 + t1 < 1:
                            errors.append(f"scenario7 callback-timeout requires >=1 timeout (got {t0}/{t1})")
                        if int(kv["thread_err"]) != 0:
                            errors.append(f"scenario7 callback-timeout thread_err={kv.get('thread_err')} != 0")
                        if int(kv.get("submit_err0", "1")) != 0 or int(kv.get("submit_err1", "1")) != 0:
                            errors.append(f"scenario7 callback-timeout submit_err {kv.get('submit_err0')}/{kv.get('submit_err1')} != 0")
                        if int(kv.get("drain_rc", "-1")) != 0:
                            errors.append(f"scenario7 callback-timeout drain_rc={kv.get('drain_rc')} != 0")
                        if kv.get("cleanup") != "ok":
                            errors.append(f"scenario7 callback-timeout cleanup={kv.get('cleanup')} != ok")
                    except (KeyError, ValueError) as exc:
                        errors.append(f"scenario7 callback-timeout detail malformed: {cb_lines[0]} ({exc})")
                alloc_lines = [l for l in lines if "XCORE FAULT alloc-fail " in l]
                if len(alloc_lines) != 4:
                    errors.append(f"scenario7 alloc-fail detail lines {len(alloc_lines)} != 4")
                else:
                    slots = []
                    for l in alloc_lines:
                        kv = dict(re.findall(r"(\w+)=([^\s]+)", l))
                        try:
                            slot = int(kv["slot"]); slots.append(slot)
                            if slot < 1 or slot > 4:
                                errors.append(f"scenario7 alloc-fail slot={slot} out of 1..4")
                            if int(kv["err"]) != -12:
                                errors.append(f"scenario7 alloc-fail slot={slot} err={kv.get('err')} != -12")
                            if int(kv["alloc_ok"]) != slot - 1:
                                errors.append(f"scenario7 alloc-fail slot={slot} alloc_ok={kv.get('alloc_ok')} != {slot-1}")
                            if int(kv["alloc_freed"]) != int(kv["alloc_ok"]):
                                errors.append(f"scenario7 alloc-fail slot={slot} alloc_freed={kv.get('alloc_freed')} != alloc_ok={kv.get('alloc_ok')}")
                            if int(kv["submit_delta"]) != 0 or int(kv["issue_delta"]) != 0:
                                errors.append(f"scenario7 alloc-fail slot={slot} unexpected submit/issue {kv.get('submit_delta')}/{kv.get('issue_delta')}")
                            if kv.get("cleanup") != "ok":
                                errors.append(f"scenario7 alloc-fail slot={slot} cleanup={kv.get('cleanup')} != ok")
                        except (KeyError, ValueError) as exc:
                            errors.append(f"scenario7 alloc-fail detail malformed: {l} ({exc})")
                    if sorted(slots) != [1, 2, 3, 4]:
                        errors.append(f"scenario7 alloc-fail slots {sorted(slots)} != 1..4")
                xfault = {}
                for l in lines:
                    if "XTERM FAULT kind=" not in l:
                        continue
                    kv = dict(re.findall(r"(\w+)=([^\s]+)", l))
                    kind_m = re.search(r"kind=(\S+)", l)
                    if not kind_m:
                        continue
                    k = kind_m.group(1)
                    if k in xfault:
                        errors.append(f"scenario7 duplicate XTERM FAULT kind={k}")
                    xfault[k] = kv
                for k in ("terminate-timeout", "thread-create-failure"):
                    kv = xfault.get(k)
                    if not kv:
                        errors.append(f"scenario7 missing XTERM FAULT kind={k}")
                        continue
                    if kv.get("fault_seen") != "1" or kv.get("old_cb") != "0" or kv.get("cookie_status") != "DMA_ERROR" or kv.get("drain_rc") != "0" or kv.get("cleanup") != "ok":
                        errors.append(f"scenario7 inconsistent XTERM FAULT kind={k}: {kv}")
                kv = xfault.get("reuse-timeout")
                if not kv:
                    errors.append("scenario7 missing XTERM FAULT kind=reuse-timeout")
                elif kv.get("fault_seen") != "1" or kv.get("old_cb_final") != "0" or kv.get("reuse_status") != "DMA_ERROR" or kv.get("drain_rc") != "0" or kv.get("cleanup") != "ok":
                    errors.append(f"scenario7 inconsistent XTERM FAULT kind=reuse-timeout: {kv}")
                suite_marker = "VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail-suite PASS"
                rec_marker = "VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail recovery round PASS"
                suite_idx = [i for i, l in enumerate(lines) if suite_marker in l]
                rec_idx = [i for i, l in enumerate(lines) if rec_marker in l]
                round_idx = [i for i, l in enumerate(lines) if "VCORE_DMA_TEST: XCORE round=" in l]
                if len(suite_idx) != 1 or len(rec_idx) != 1:
                    errors.append(f"scenario7 recovery markers unique check failed suite={suite_idx} recovery={rec_idx}")
                elif suite_idx[0] >= rec_idx[0]:
                    errors.append(f"scenario7 suite/recovery markers order invalid suite={suite_idx[0]} recovery={rec_idx[0]}")
                if len(round_idx) != 1:
                    errors.append(f"scenario7 recovery XCORE round lines {len(round_idx)} != 1")
                else:
                    if (len(suite_idx) == 1 and len(rec_idx) == 1 and
                            not (suite_idx[0] < round_idx[0] < rec_idx[0])):
                        errors.append(f"scenario7 recovery round order invalid suite={suite_idx[0]} round={round_idx[0]} recovery_marker={rec_idx[0]}")
                    validate_xcore_round_line(lines[round_idx[0]], args.expect_cpus,
                                              set(), set(), require_round=0)
            if exp == 3:
                starts = [l for l in lines if "quiesce: barrier start" in l]
                dones = [l for l in lines if "quiesce: barrier done" in l]
                conts = [l for l in lines if "synchronize: serialized behind active drain caller" in l]
                if len(starts) != 1:
                    errors.append(f"scenario3 barrier start lines {len(starts)} != 1")
                if len(dones) != 1:
                    errors.append(f"scenario3 barrier done lines {len(dones)} != 1")
                # Single-core R3 baseline requires exactly one contention message.
                # On SMP, dma_release_channel() calls device_synchronize() and then
                # device_free_chan_resources(), each of which enters the driver's
                # vcore_dma_synchronize(), while remove() also synchronizes; two
                # serialized messages are therefore legitimate, but at least one
                # must overlap the single barrier round.
                if args.expect_cpus > 1:
                    if len(conts) < 1 or len(conts) > 2:
                        errors.append(f"scenario3 SMP serialized-contention lines {len(conts)} not in 1..2")
                elif len(conts) != 1:
                    errors.append(f"scenario3 serialized-contention lines {len(conts)} != 1")
                if len(starts) == 1 and len(dones) == 1 and conts:
                    sm = re.search(r"quiesce: barrier start count=(\d+)", starts[0])
                    dm = re.search(r"quiesce: barrier done status=([0-9a-fA-F]+)", dones[0])
                    st_ts = line_ts(starts[0])
                    dn_ts = line_ts(dones[0])
                    cts = [line_ts(c) for c in conts]
                    if not sm or int(sm.group(1)) != 1:
                        errors.append(f"scenario3 barrier start count invalid: {starts[0]}")
                    if not dm or int(dm.group(1), 16) != 0x2:
                        errors.append(f"scenario3 barrier done status != 0x2: {dones[0]}")
                    if args.expect_cpus > 1:
                        if None in (st_ts, dn_ts) or any(t is None for t in cts) or st_ts >= dn_ts:
                            errors.append(f"scenario3 missing/invalid timestamps start={st_ts} contention={cts} done={dn_ts}")
                        else:
                            # With two synchronize callers, the waiter can log contention
                            # just before the holder reaches barrier_start (while the holder
                            # already owns sync_lock), and a second waiter can log just
                            # after barrier_done before the holder unlocks. Keep the check
                            # tied to the barrier window with 50 ms adjacency slack.
                            slack = 0.05
                            for t in cts:
                                if t < st_ts - slack or t > dn_ts + slack:
                                    errors.append(f"scenario3 SMP contention not adjacent to barrier window: start={st_ts} contention={cts} done={dn_ts}")
                    else:
                        ct_ts = cts[0]
                        if None in (st_ts, ct_ts, dn_ts) or not (st_ts < ct_ts < dn_ts):
                            errors.append(f"scenario3 barrier/contention order invalid: start={st_ts} contention={ct_ts} done={dn_ts}")
            # 14-E cross-core CONC_CPUS evidence for scenario 3/4 on SMP
            conc_lines = []
            for l in lines:
                cm = re.search(r"VCORE_DMA_TEST: CONC_CPUS mode=(\d+) cpus=(\d+) target_remove=(-?\d+) target_release=(-?\d+) actual_remove=(-?\d+) actual_release=(-?\d+)", l)
                if cm:
                    conc_lines.append(tuple(map(int, cm.groups())))
            if args.expect_cpus > 1 and exp in (3, 4):
                want_mode = 4 if exp == 3 else 5
                matched = [c for c in conc_lines if c[0] == want_mode]
                if len(matched) != 1:
                    errors.append(f"scenario{exp} cross-core CONC_CPUS mode={want_mode} lines {len(matched)} != 1")
                else:
                    mode_v, cpus_v, tr, trel, ar, arel = matched[0]
                    if cpus_v != args.expect_cpus:
                        errors.append(f"CONC_CPUS cpus={cpus_v} != expected {args.expect_cpus}")
                    if ar < 0 or arel < 0 or ar == arel:
                        errors.append(f"CONC_CPUS mode={want_mode} actual CPUs not distinct: {ar}/{arel}")
                    if (tr, trel) != (0, 1) or (ar, arel) != (0, 1):
                        errors.append(f"CONC_CPUS mode={want_mode} binding mismatch target={tr}/{trel} actual={ar}/{arel}")
            if exp in (5, 6):
                if args.expect_xcore_rounds is None:
                    errors.append(f"scenario{exp} requires --expect-xcore-rounds")
                else:
                    nr = args.expect_xcore_rounds
                    if exp == 5:
                        xl = [l for l in lines if "VCORE_DMA_TEST: XCORE round=" in l]
                        if len(xl) != nr:
                            errors.append(f"XCORE round lines {len(xl)} != expected {nr}")
                        rnums = []
                        all_cookies = set()
                        orders4 = set()
                        for l in xl:
                            res = validate_xcore_round_line(l, args.expect_cpus,
                                                            all_cookies, orders4)
                            if res:
                                rnums.append(res["round"])
                        if nr and sorted(rnums) != list(range(nr)):
                            errors.append(f"XCORE round numbers {sorted(rnums)} != 0..{nr-1}")
                        if nr >= 2 and len(xl) == nr:
                            subs = set(); irqs = set()
                            for l in xl:
                                kv = dict(re.findall(r"(\w+)=([^\s]+)", l))
                                try:
                                    subs.add(int(kv["submit_cpu0"])); irqs.add(int(kv["irq_cpu"]))
                                except Exception:
                                    pass
                            if args.expect_cpus == 2:
                                if len(subs) < 2 or len(irqs) < 2:
                                    errors.append(f"XCORE 2-cpu role swap not covered across rounds: submit_cpus={subs} irq_cpus={irqs}")
                            elif args.expect_cpus == 4:
                                if len(orders4) < 2:
                                    errors.append(f"XCORE 4-cpu submit role swap not covered across rounds: orders={orders4}")
                                if irqs != {2}:
                                    errors.append(f"XCORE 4-cpu IRQ CPU set {irqs} != {{2}}")
                    else:
                        tl = [l for l in lines if "VCORE_DMA_TEST: XTERM round=" in l]
                        if len(tl) != nr:
                            errors.append(f"XTERM round lines {len(tl)} != expected {nr}")
                        rnums = []
                        for l in tl:
                            kv = dict(re.findall(r"(\w+)=([^\s]+)", l))
                            try:
                                rn = int(kv["round"]); rnums.append(rn)
                                cpus = int(kv["cpus"])
                                sc, at = int(kv["submit_cpu"]), int(kv["actual_submit"])
                                tc, act = int(kv["term_cpu"]), int(kv["actual_term"])
                                if cpus != args.expect_cpus:
                                    errors.append(f"XTERM round={rn} cpus={cpus} != {args.expect_cpus}")
                                if at != sc or act != tc:
                                    errors.append(f"XTERM round={rn} actual CPU mismatch submit {at}/{sc} term {act}/{tc}")
                                if sc == tc:
                                    errors.append(f"XTERM round={rn} submit CPU equals term CPU {sc}")
                                if cpus == 2:
                                    if {sc, tc} != {0, 1}:
                                        errors.append(f"XTERM round={rn} 2-cpu submit/term CPUs {sc}/{tc} not complementary")
                                elif cpus == 4:
                                    if sc not in (0, 1):
                                        errors.append(f"XTERM round={rn} 4-cpu submit CPU {sc} not 0/1")
                                    if tc != 3:
                                        errors.append(f"XTERM round={rn} term CPU {tc} != 3 for 4-core topology")
                                else:
                                    errors.append(f"XTERM round={rn} unsupported cpus={cpus}")
                                if kv.get("active_confirmed") != "1":
                                    errors.append(f"XTERM round={rn} active not confirmed")
                                if kv.get("submit_err") != "0" or kv.get("term_ret") != "0":
                                    errors.append(f"XTERM round={rn} submit/term error")
                                if kv.get("barrier_delta") != "1":
                                    errors.append(f"XTERM round={rn} barrier_delta={kv.get('barrier_delta')} != 1")
                                if kv.get("old_cb") != "0":
                                    errors.append(f"XTERM round={rn} old callback count={kv.get('old_cb')}")
                                if kv.get("old_cb_final") != "0":
                                    errors.append(f"XTERM round={rn} final old callback count={kv.get('old_cb_final')}")
                                obcpu = int(kv.get("old_cb_cpu", "-1"))
                                if obcpu != -1 and not (0 <= obcpu < cpus):
                                    errors.append(f"XTERM round={rn} old_cb_cpu invalid/offline {obcpu} cpus={cpus}")
                                old_ck = int(kv.get("old_cookie", "0"))
                                reuse_ck = int(kv.get("reuse_cookie", "0"))
                                if old_ck <= 0 or reuse_ck <= 0 or old_ck == reuse_ck:
                                    errors.append(f"XTERM round={rn} cancel/reuse cookies invalid {old_ck}/{reuse_ck}")
                                rlen = int(kv.get("reuse_len", "0"))
                                if rlen <= 0 or rlen >= 16384:
                                    errors.append(f"XTERM round={rn} reuse_len {rlen} not shorter than old transfer")
                                for key in ("guard_ok", "tail_ok", "pattern_ok", "new_src_ok", "final_sync_ok"):
                                    if kv.get(key) != "1":
                                        errors.append(f"XTERM round={rn} {key}={kv.get(key)} != 1")
                                if kv.get("cookie_status") != "DMA_ERROR":
                                    errors.append(f"XTERM round={rn} canceled cookie status={kv.get('cookie_status')}")
                                if kv.get("reuse") != "ok":
                                    errors.append(f"XTERM round={rn} reuse check failed")
                            except (KeyError, ValueError) as exc:
                                errors.append(f"XTERM round line malformed: {l} ({exc})")
                        if nr and sorted(rnums) != list(range(nr)):
                            errors.append(f"XTERM round numbers {sorted(rnums)} != 0..{nr-1}")
                        if nr >= 2 and len(tl) == nr:
                            subs = set()
                            for l in tl:
                                kv = dict(re.findall(r"(\w+)=([^\s]+)", l))
                                try:
                                    subs.add(int(kv["submit_cpu"]))
                                except Exception:
                                    pass
                            if args.expect_cpus == 2 and len(subs) < 2:
                                errors.append(f"XTERM 2-cpu submit role swap not covered: {subs}")
                            if args.expect_cpus == 4 and subs != {0, 1}:
                                errors.append(f"XTERM 4-cpu submit CPUs {subs} != {{0,1}}")
                        bstarts = [int(x) for x in re.findall(r"quiesce: barrier start count=(\d+)", text)]
                        bdones = [x for x in re.findall(r"quiesce: barrier done status=([0-9a-fA-F]+)", text)]
                        if len(bstarts) != nr or sorted(bstarts) != list(range(1, nr + 1)):
                            errors.append(f"XTERM barrier start lines {bstarts} != 1..{nr}")
                        if len(bdones) != nr or any(int(x, 16) != 0x2 for x in bdones):
                            errors.append(f"XTERM barrier done lines {bdones} != {nr} x status 0x2")

    elif args.mode == "probe-fail":
        if not re.search(r"probe: invalid DMA range", text):
            errors.append("missing expected probe invalid range error")
        if has(r"registered dmaengine device dma0"):
            errors.append("dmaengine registered despite invalid window")
        if not has(r"expected probe failure OK"):
            errors.append("missing expected probe failure confirmation")
        if has(r"VCORE_DMA_SELFTEST: PASS"):
            errors.append("selftest ran despite invalid window")

    elif args.mode == "selftest-fail-reprobe":
        if not re.search(r"finit_module /vcore_dma\.ko .* ret=0 ", text):
            errors.append("first vcore_dma module load not successful")
        if not has(r"VCORE_DMA_SELFTEST: FAIL"):
            errors.append("missing initial selftest FAIL")
        if not has(r"probe: self-test failed"):
            errors.append("missing probe self-test failure")
        if not has(r"expected selftest failure OK"):
            errors.append("missing expected selftest failure confirmation")
        if not re.search(r"delete_module vcore_dma ret=0 ", text):
            errors.append("delete_module vcore_dma failed")
        if not has(r"retry probe bound OK"):
            errors.append("missing retry probe bound confirmation")
        # After retry, driver must be fully functional.
        passes = len(re.findall(r"VCORE_DMA_SELFTEST: PASS", text))
        if passes < 1:
            errors.append("missing retry selftest PASS")
        if not has(r"registered dmaengine device dma0"):
            errors.append("missing dmaengine registration after retry")
        if threads:
            for name, iters in threads:
                sums = re.findall(
                    rf"dmatest: {re.escape(name)}: summary (\d+) tests, (\d+) failures", text)
                if len(sums) != 1 or tuple(map(int, sums[0])) != (iters, 0):
                    errors.append(f"retry {name}: summary {sums} != ({iters}, 0)")
                results = re.findall(
                    rf"dmatest: {re.escape(name)}: result #\d+: '([^']*)'", text)
                if len(results) != iters or any(r != "test passed" for r in results):
                    errors.append(f"retry {name}: results {results}")
        if not has(r"VCORE_DMA_TEST: PASS"):
            if has(r"vcore_dma_test module loaded"):
                errors.append("test module failed to report PASS")

    if errors:
        print(f"LOG VALIDATION FAIL: {args.log}")
        for e in errors:
            print("  -", e)
        return 1
    print(f"LOG VALIDATION PASS: {args.log} (mode={args.mode})")
    return 0


if __name__ == "__main__":
    sys.exit(main())

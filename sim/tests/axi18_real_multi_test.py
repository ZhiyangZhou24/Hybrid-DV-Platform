#!/usr/bin/env python3
"""AXI-18 real multi-instance integration: two concurrent QEMU + SV/Verilator
cosim instances with independent instance configs (bridge/shm, RAM, socket,
logs, manifests/locks), distinct guest data signatures, MMIO/CSR/reverse-RAM/
IRQ validation, process supervision, true in-flight barriers (both instances
hold unfinished forward/reverse transactions before release or kill), single-
instance abnormal exit while the other continues to FINISH/PASS after release,
cleanup/recovery and restart after failure."""
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
sys.path.insert(0, str(SCRIPTS))
import axi_instance  # noqa: E402

SUPERVISOR = SCRIPTS / "sim_supervisor.py"
VERILATOR = os.environ.get("VERILATOR") or shutil.which("verilator")
QEMU_BIN = os.environ.get("QEMU_BIN") or str(REPO / "build/qemu/build/qemu-system-aarch64")
CC_A64 = os.environ.get("CC_A64", "clang")
LD_LLD = os.environ.get("LD_LLD", "ld.lld")


def resolve_exec(x):
    if "/" in x:
        return os.path.abspath(x)
    return shutil.which(x) or x


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def read_text(p):
    try:
        return Path(p).read_text(errors="replace")
    except FileNotFoundError:
        return ""


def kv_line(text, prefix):
    for line in reversed(text.splitlines()):
        if line.startswith(prefix):
            out = {}
            for tok in line[len(prefix):].strip().split():
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    out[k] = v
            return out
    return None


def iv(d, k):
    return int(d[k], 0)


def barrier_pending(cfg, inst):
    """True in-flight barrier state: marker emitted, no completion markers,
    forward START AW/W accepted but B/R pending, reverse AR/R pending and
    QEMU forward bridge transaction still outstanding."""
    sv = read_text(cfg.sv_log)
    uart = read_text(cfg.uart_log)
    b = kv_line(sv, "AXI_SOC_INFLIGHT_READY")
    if b is None:
        return False, "missing AXI_SOC_INFLIGHT_READY"
    for bad in ("AXI_SOC_TEST: PASS", "AXI_SOC_TEST: FAIL",
                "AXI_SOC_BARRIER_DELTA", "AXI_SOC_INFLIGHT_RELEASED",
                "VCORE_FINISH"):
        if bad in sv:
            return False, f"premature {bad} before release"
    if "GUEST_AXI2_BIDIR_PASS" in uart or "GUEST_AXI2_BIDIR_FAIL" in uart:
        return False, "premature guest completion before release"
    try:
        ok = (iv(b, "fwd_aw") == 1 and iv(b, "fwd_w") == 1 and
              iv(b, "fwd_b") == 0 and iv(b, "fwd_ar") == 0 and
              iv(b, "fwd_r") == 0 and iv(b, "rev_ar") == 0 and
              iv(b, "rev_r") == 0 and iv(b, "irq_falls") == 0 and
              iv(b, "backend") == 0 and iv(b, "bridge_inflight") == 1 and
              iv(b, "finished") == 0 and int(b["result"], 16) == 0)
    except Exception as exc:
        return False, f"barrier parse error: {exc}"
    if not ok:
        return False, f"unexpected barrier counts: {b}"
    return True, f"barrier={b}"


def post_release_ok(cfg, expect, sig, pre_sv, pre_uart):
    """Require new handshakes/completion/IRQ/result and FINISH strictly after
    the release point, and reject pre-existing PASS/guest/FINISH markers."""
    sv = read_text(cfg.sv_log)
    uart = read_text(cfg.uart_log)
    if "AXI_SOC_TEST: PASS" in pre_sv or "VCORE_FINISH" in pre_sv or \
            "AXI_SOC_INFLIGHT_RELEASED" in pre_sv or "AXI_SOC_BARRIER_DELTA" in pre_sv:
        return False, "pre-release SV snapshot already contained completion"
    if "GUEST_AXI2_BIDIR_PASS" in pre_uart or "GUEST_AXI2_BIDIR_FAIL" in pre_uart:
        return False, "pre-release UART snapshot already contained guest result"
    b = kv_line(sv, "AXI_SOC_INFLIGHT_READY")
    rel = kv_line(sv, "AXI_SOC_INFLIGHT_RELEASED")
    p = kv_line(sv, "AXI_SOC_TEST: PASS")
    d = kv_line(sv, "AXI_SOC_BARRIER_DELTA")
    if b is None or rel is None or p is None or d is None:
        return False, f"missing markers b={b is not None} rel={rel is not None} pass={p is not None} delta={d is not None}"
    marks = ["AXI_SOC_INFLIGHT_READY", "AXI_SOC_INFLIGHT_RELEASED",
             "VCORE_FINISH code=0", "AXI_SOC_BARRIER_DELTA",
             "AXI_SOC_TEST: PASS"]
    positions = [sv.find(m) for m in marks]
    if any(pos < 0 for pos in positions) or positions != sorted(positions):
        return False, f"marker ordering wrong positions={positions} marks={marks}"
    if "GUEST_AXI2_BIDIR_PASS" not in uart:
        return False, "missing guest PASS after release"
    sig_marker = f"GUEST_AXI18_SIG=0x{a_sig_hex(sig)}"
    if sig_marker not in uart:
        return False, f"missing guest signature {sig_marker}"
    try:
        deltas = {
            "fwd_b": iv(p, "fwd_b") - iv(b, "fwd_b"),
            "fwd_ar": iv(p, "fwd_ar") - iv(b, "fwd_ar"),
            "fwd_r": iv(p, "fwd_r") - iv(b, "fwd_r"),
            "rev_ar": iv(p, "rev_ar") - iv(b, "rev_ar"),
            "rev_r": iv(p, "rev_r") - iv(b, "rev_r"),
            "irq_falls": iv(p, "irq_falls") - iv(b, "irq_falls"),
            "backend": iv(p, "backend") - iv(b, "backend"),
        }
        ok = (all(v > 0 for v in deltas.values()) and
              iv(p, "irq_rises") >= 1 and iv(p, "irq_falls") >= 1 and
              int(p["result"], 16) == expect and
              iv(d, "d_fwd_b") > 0 and iv(d, "d_fwd_ar") > 0 and
              iv(d, "d_fwd_r") > 0 and iv(d, "d_rev_ar") > 0 and
              iv(d, "d_rev_r") > 0 and iv(d, "d_irq_falls") > 0 and
              int(d["result"], 16) == expect)
    except Exception as exc:
        return False, f"post-release parse error: {exc}"
    if not ok:
        return False, f"post-release deltas={deltas} pass={p} delta={d}"
    return True, f"barrier={b} pass={p} delta={d} deltas={deltas}"


def run(cmd, cwd=None, timeout=120):
    cp = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, text=True, timeout=timeout)
    if cp.returncode != 0:
        raise RuntimeError(f"command failed rc={cp.returncode}: {' '.join(map(str, cmd))}\n{cp.stdout}")
    return cp.stdout


def build_all(tmp):
    verilator = resolve_exec(VERILATOR)
    qemu = resolve_exec(QEMU_BIN)
    cc = resolve_exec(CC_A64)
    ld = resolve_exec(LD_LLD)
    for label, p in (("VERILATOR", verilator), ("QEMU_BIN", qemu),
                     ("CC_A64", cc), ("LD_LLD", ld)):
        if not os.path.isfile(p) or not os.access(p, os.X_OK):
            raise RuntimeError(f"missing executable {label}={p}")
    bdir = tmp / "build"
    bdir.mkdir()
    tb = bdir / "axi_soc_tb"
    cmd = [
        verilator, "--binary", "--timing", "--assert", "-Wno-fatal",
        "--timescale", "1ns/1ps", "--top-module", "axi_soc_tb",
        "--Mdir", str(bdir / "obj"),
        f"-I{REPO / 'sim/sv'}", f"-I{REPO / 'sim/tests'}",
        "-CFLAGS", f"-I{REPO / 'shared'} -I{REPO / 'sim/bridge'} -O2",
        str(REPO / "sim/tests/axi_soc_tb.sv"),
        str(REPO / "sim/tests/axi_bidir_dut.sv"),
        str(REPO / "sim/sv/qemu_soc.sv"),
        str(REPO / "sim/sv/qemu_axi_master.sv"),
        str(REPO / "sim/sv/qemu_axi_slave.sv"),
        str(REPO / "sim/sv/axi_qemu_backend.sv"),
        str(REPO / "sim/bridge/dpi_bridge.c"),
        "-o", str(tb),
    ]
    run(cmd)
    asc = ["--target=aarch64-none-elf", "-ffreestanding", "-nostdlib", "-O2",
           "-fno-stack-protector", "-mgeneral-regs-only"]
    start_o = bdir / "start.o"
    run([cc, *asc, "-c", str(REPO / "sim/guest/start.S"), "-o", str(start_o)])
    guests = {}

    def build_guest(tag, desc, expect, sig):
        obj = bdir / f"guest_{tag}.o"
        elf = bdir / f"guest_{tag}.elf"
        run([cc, *asc,
             f"-DDESC_VALUE=0x{desc:016X}ULL",
             f"-DEXPECT_XOR=0x{expect:08X}U",
             f"-DGUEST_SIG=0x{sig:08X}U",
             "-c", str(REPO / "sim/guest/axi_bidir.c"), "-o", str(obj)])
        run([ld, "-T", str(REPO / "sim/guest/link.ld"),
             "-o", str(elf), str(start_o), str(obj)])
        guests[tag] = elf

    # A/B normal parallel signatures and A-restart signature (all distinct).
    build_guest("A", 0x1111111122222222, 0x33333333, 0xA18A0001)
    build_guest("B", 0x4444444488888888, 0xCCCCCCCC, 0xA18B0002)
    build_guest("A2", 0x55555555AAAAAAAA, 0xFFFFFFFF, 0xA18A1003)
    return {"tb": tb, "qemu": qemu, "guests": guests}


def child_pids(pid):
    out = []
    try:
        txt = Path(f"/proc/{pid}/task/{pid}/children").read_text().strip()
        if txt:
            return [int(x) for x in txt.split()]
    except Exception:
        pass
    for ent in os.scandir("/proc"):
        if not ent.name.isdigit():
            continue
        try:
            data = Path(f"/proc/{ent.name}/stat").read_text()
            rp = data.rfind(")")
            rest = data[rp + 2:].split()
            if int(rest[1]) == pid:
                out.append(int(ent.name))
        except Exception:
            pass
    return out


def proc_alive(pid):
    try:
        data = Path(f"/proc/{pid}/stat").read_text()
        rp = data.rfind(")")
        return data[rp + 2:].split()[0] != "Z"
    except FileNotFoundError:
        return False


class RealInstance:
    def __init__(self, root, name, sig, cfg, guest_elf, expect, build,
                 gate=None, qemu_exit_action="wait-sv"):
        self.root = root
        self.name = name
        self.sig = sig
        self.cfg = cfg
        self.guest_elf = guest_elf
        self.expect = expect
        self.build = build
        self.gate = Path(gate) if gate is not None else None
        self.qemu_exit_action = qemu_exit_action
        if self.gate is not None and self.gate.exists():
            raise RuntimeError(f"gate path already exists: {self.gate}")
        self.meta = root / f"ctrl-{name}-{time.time_ns()}.json"
        self.stdout = root / f"supervisor-{name}-{time.time_ns()}.log"
        self.proc = None

    def start(self):
        cfg = self.cfg
        b = self.build
        args = [
            sys.executable, str(SUPERVISOR), "--name", self.name,
            "--sv-cmd", str(b["tb"]),
            "--sv-arg", f"+DPI_SHM={cfg.bridge_path}",
            "--sv-arg", f"+EXPECT_RESULT={self.expect:08x}",
            "--sv-log", str(cfg.sv_log),
            "--sv-ready-marker", "AXI_SOC_READY", "--ready-timeout", "20",
            "--qemu-cmd", b["qemu"],
            "--qemu-arg=-M", "--qemu-arg=virt,uvm-proxy=on,gic-version=3,memory-backend=ram",
            "--qemu-arg=-object",
            "--qemu-arg", f"memory-backend-file,id=ram,size={cfg.ram_size},mem-path={cfg.ram_path},share=on",
            "--qemu-arg=-cpu", "--qemu-arg=cortex-a57",
            "--qemu-arg=-m", "--qemu-arg=256",
            "--qemu-arg=-accel", "--qemu-arg=tcg,thread=multi",
            "--qemu-arg=-display", "--qemu-arg=none",
            "--qemu-arg=-monitor", "--qemu-arg=none",
            "--qemu-arg=-kernel", "--qemu-arg", str(self.guest_elf),
            "--qemu-arg=-serial", "--qemu-arg", f"file:{cfg.uart_log}",
            "--qemu-arg=-global", "--qemu-arg", f"axi-proxy.shm-path={cfg.bridge_path}",
            "--qemu-arg=-global", "--qemu-arg=axi-proxy.reverse=on",
            "--qemu-log", str(cfg.qemu_log),
            "--overall-timeout", "40", "--exit-grace", "3", "--terminate-grace", "1",
            "--sv-exit-action", "terminate-qemu",
            "--qemu-exit-action", self.qemu_exit_action,
            "--drain-ms", "100", "--meta-file", str(self.meta), "--shm", str(cfg.bridge_path),
            "--require-text", f"{cfg.sv_log}::AXI_SOC_TEST: PASS",
            "--require-text", f"{cfg.sv_log}::VCORE_FINISH code=0",
            "--require-text", f"{cfg.sv_log}::result=0x{self.expect:08x}",
            "--require-text", f"{cfg.uart_log}::GUEST_AXI2_BIDIR_PASS",
            "--require-text", f"{cfg.uart_log}::GUEST_AXI18_SIG=0x{a_sig_hex(self.sig)}",
        ]
        if self.gate is not None:
            args += ["--sv-arg", f"+INFLIGHT_GATE={self.gate}",
                     "--require-text", f"{cfg.sv_log}::AXI_SOC_INFLIGHT_READY",
                     "--require-text", f"{cfg.sv_log}::AXI_SOC_INFLIGHT_RELEASED"]
        self.outfp = open(self.stdout, "w")
        self.proc = subprocess.Popen(args, stdout=self.outfp,
                                     stderr=subprocess.STDOUT, text=True)
        return self

    def wait_marker(self, marker, timeout=30.0):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if marker in read_text(self.cfg.sv_log):
                return True
            if self.proc.poll() is not None:
                return False
            time.sleep(0.02)
        return False

    def release(self):
        if self.gate is None:
            raise RuntimeError("instance has no gate")
        self.gate.write_text("release\n")

    def wait(self, timeout=40.0):
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=2)
            raise RuntimeError(f"supervisor {self.name} timeout")
        self.outfp.close()
        meta = json.loads(self.meta.read_text()) if self.meta.exists() else {}
        return rc, meta

    def qemu_child(self):
        for pid in child_pids(self.proc.pid):
            try:
                cmd = Path(f"/proc/{pid}/cmdline").read_bytes().decode(errors="replace")
                if "qemu-system" in cmd:
                    return pid
            except Exception:
                pass
        return None

    def close(self):
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill(); self.proc.wait(timeout=2)
        try:
            self.outfp.close()
        except Exception:
            pass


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

    events = []

    def event(stage, name, detail=""):
        t = time.monotonic_ns()
        events.append({"stage": stage, "name": name, "t_ns": t, "detail": detail})
        print(f"EVENT t_ns={t} stage={stage} name={name} {detail}")
        return t

    tmp = Path(tempfile.mkdtemp(prefix="hdvp-axi18-real-"))
    instances = []
    configs = []
    try:
        build = build_all(tmp)
        root = tmp / "instances"
        root.mkdir()

        # -------- Phase 1: two real cosim instances run in parallel --------
        res = {}
        gates = {}
        for name, sig, tag, desc, expect in (
            ("realA1", "SIGA_REAL_1", "A", 0x1111111122222222, 0x33333333),
            ("realB1", "SIGB_REAL_2", "B", 0x4444444488888888, 0xCCCCCCCC),
        ):
            cfg = axi_instance.InstanceConfig.build(name, root, signature=sig)
            cfg.initialize(signature=sig)
            configs.append(cfg)
            gate = root / f"gate-{name}"
            gates[name] = gate
            inst = RealInstance(root, name, sig, cfg, build["guests"][tag],
                                expect, build, gate=gate)
            inst.start(); instances.append(inst)
            res[name] = (cfg, inst, expect, sig)
        # Both must reach the in-flight barrier (unfinished forward START/B,
        # pending reverse AR, no PASS/FINISH/guest result) while both live.
        both_ready = all(res[n][1].wait_marker("AXI_SOC_INFLIGHT_READY", 30) for n in res)
        overlap = all(res[n][1].proc.poll() is None for n in res)
        pending = {n: barrier_pending(res[n][0], res[n][1]) for n in res}
        check(both_ready and overlap, "real_parallel_two_instances_overlap",
              f"ready={both_ready} overlap={overlap}")
        check(all(ok for ok, _ in pending.values()),
              "real_parallel_inflight_barrier_pending",
              f"pending={ {n: d for n, (ok, d) in pending.items()} }")
        for n, (ok, detail) in pending.items():
            print(f"BARRIER_COUNTS stage=parallel instance={n} {detail}")
        pre_sv = {n: read_text(res[n][0].sv_log) for n in res}
        pre_uart = {n: read_text(res[n][0].uart_log) for n in res}
        t_both_barrier = event("parallel", "both_inflight_barrier",
                               f"A={pending['realA1'][1]} B={pending['realB1'][1]}")
        for name in res:
            res[name][1].release()
        t_both_release = event("parallel", "both_gates_released")
        exits = {}
        for name, (cfg, inst, expect, sig) in res.items():
            rc, meta = inst.wait(40)
            exits[name] = (rc, meta)
        t_both_pass = event("parallel", "both_supervisors_exited",
                            f"A={exits['realA1'][0]}/{exits['realA1'][1].get('status')} "
                            f"B={exits['realB1'][0]}/{exits['realB1'][1].get('status')}")
        a_cfg, a_inst, a_exp, a_sig = res["realA1"]
        b_cfg, b_inst, b_exp, b_sig = res["realB1"]
        a_sv = read_text(a_cfg.sv_log); b_sv = read_text(b_cfg.sv_log)
        a_uart = read_text(a_cfg.uart_log); b_uart = read_text(b_cfg.uart_log)
        a_post = post_release_ok(a_cfg, a_exp, a_sig, pre_sv["realA1"], pre_uart["realA1"])
        b_post = post_release_ok(b_cfg, b_exp, b_sig, pre_sv["realB1"], pre_uart["realB1"])
        a_ok = (exits["realA1"][0] == 0 and exits["realA1"][1].get("status") == "PASS" and
                exits["realA1"][1].get("reason") == "sv_exit_clean" and
                f"result=0x{a_exp:08x}" in a_sv and "irq_rises=1" in a_sv and "irq_falls=1" in a_sv and
                f"GUEST_AXI18_SIG=0x{a_sig_hex(a_sig)}" in a_uart and
                "GUEST_AXI2_BIDIR_PASS" in a_uart and
                exits["realA1"][1].get("group_cleanup", {}).get("sv", {}).get("cleanup_ok") is True and
                exits["realA1"][1].get("group_cleanup", {}).get("qemu", {}).get("cleanup_ok") is True)
        b_ok = (exits["realB1"][0] == 0 and exits["realB1"][1].get("status") == "PASS" and
                exits["realB1"][1].get("reason") == "sv_exit_clean" and
                f"result=0x{b_exp:08x}" in b_sv and "irq_rises=1" in b_sv and "irq_falls=1" in b_sv and
                f"GUEST_AXI18_SIG=0x{a_sig_hex(b_sig)}" in b_uart and
                "GUEST_AXI2_BIDIR_PASS" in b_uart and
                exits["realB1"][1].get("group_cleanup", {}).get("sv", {}).get("cleanup_ok") is True and
                exits["realB1"][1].get("group_cleanup", {}).get("qemu", {}).get("cleanup_ok") is True)
        check(a_ok and b_ok, "real_parallel_distinct_runs_pass_with_irq_mmio",
              f"A={exits['realA1']} B={exits['realB1']} a_sv={a_sv[-240:]} b_sv={b_sv[-240:]}")
        check(a_post[0] and b_post[0], "real_parallel_post_release_progress",
              f"A={a_post} B={b_post}")
        print(f"POST_RELEASE stage=parallel A={a_post[1]} B={b_post[1]}")
        premature_rejected = (
            not post_release_ok(a_cfg, a_exp, a_sig, a_sv, pre_uart["realA1"])[0] and
            not post_release_ok(a_cfg, a_exp, a_sig, pre_sv["realA1"], a_uart)[0])
        check(premature_rejected, "real_parallel_reject_prefinished_pass",
              "post_release_ok must reject pre-existing PASS/FINISH or guest result")
        check(t_both_barrier < t_both_release <= t_both_pass,
              "real_parallel_barrier_event_order",
              f"barrier={t_both_barrier} release={t_both_release} pass={t_both_pass}")
        # Independent instance resources/signatures/logs/RAM/processes.
        paths = {
            "bridge": (a_cfg.bridge_path, b_cfg.bridge_path),
            "ram": (a_cfg.ram_path, b_cfg.ram_path),
            "socket": (a_cfg.socket_path, b_cfg.socket_path),
            "qemu_log": (a_cfg.qemu_log, b_cfg.qemu_log),
            "sv_log": (a_cfg.sv_log, b_cfg.sv_log),
            "uart_log": (a_cfg.uart_log, b_cfg.uart_log),
            "manifest": (a_cfg.manifest_path, b_cfg.manifest_path),
        }
        distinct = all(x != y for x, y in paths.values())
        inodes = all(os.stat(x).st_ino != os.stat(y).st_ino for x, y in paths.values()
                     if x.exists() and y.exists() and x.suffix != ".sock")
        ram_a = a_cfg.ram_path.read_bytes()
        ram_b = b_cfg.ram_path.read_bytes()
        ram_ok = (ram_a[:8] == (0x1111111122222222).to_bytes(8, "little") and
                  ram_b[:8] == (0x4444444488888888).to_bytes(8, "little") and
                  ram_a[:8] != ram_b[:8])
        log_ok = (a_sig_hex(a_sig) in a_uart and a_sig_hex(b_sig) in b_uart and
                  a_sig_hex(b_sig) not in a_uart and a_sig_hex(a_sig) not in b_uart and
                  f"result=0x{a_exp:08x}" in a_sv and f"result=0x{b_exp:08x}" in b_sv)
        pids_ok = True
        for name in ("realA1", "realB1"):
            meta = exits[name][1]
            for pid in meta.get("pids", {}).values():
                if proc_alive(pid):
                    pids_ok = False
        check(distinct and inodes and ram_ok and log_ok and pids_ok,
              "real_parallel_independent_shm_ram_logs_processes",
              f"distinct={distinct} inodes={inodes} ram={ram_ok} logs={log_ok} pids={pids_ok}")
        # Normal cleanup of both instances (identity verified).
        a_clean = a_cfg.cleanup()
        b_clean = b_cfg.cleanup()
        check(a_clean.get("status") == "CLEANED" and
              b_clean.get("status") == "CLEANED" and not a_cfg.base_dir.exists() and
              not b_cfg.base_dir.exists(),
              "real_parallel_cleanup", f"A={a_clean} B={b_clean}")

        # -------- Phase 2: abnormal exit of one while another continues -----
        fa_root = tmp / "fail_run"; fa_root.mkdir()
        cfg_fa = axi_instance.InstanceConfig.build("failA", fa_root, signature="SIG_FAIL_A")
        cfg_fa.initialize(signature="SIG_FAIL_A")
        configs.append(cfg_fa)
        cfg_fb = axi_instance.InstanceConfig.build("holdB", fa_root, signature="SIG_HOLD_B")
        cfg_fb.initialize(signature="SIG_HOLD_B")
        configs.append(cfg_fb)
        gate_fa = fa_root / "gate-failA"
        gate_fb = fa_root / "gate-holdB"
        inst_fa = RealInstance(fa_root, "failA", "SIG_FAIL_A", cfg_fa,
                               build["guests"]["A"], 0x33333333, build,
                               gate=gate_fa, qemu_exit_action="terminate-sv")
        inst_fb = RealInstance(fa_root, "holdB", "SIG_HOLD_B", cfg_fb,
                               build["guests"]["B"], 0xCCCCCCCC, build,
                               gate=gate_fb)
        inst_fa.start(); inst_fb.start()
        instances += [inst_fa, inst_fb]
        fa_ready = inst_fa.wait_marker("AXI_SOC_INFLIGHT_READY", 30)
        fb_ready = inst_fb.wait_marker("AXI_SOC_INFLIGHT_READY", 30)
        both_live = inst_fa.proc.poll() is None and inst_fb.proc.poll() is None
        fa_pend = barrier_pending(cfg_fa, inst_fa)
        fb_pend = barrier_pending(cfg_fb, inst_fb)
        check(fa_ready and fb_ready and both_live, "real_abnormal_both_in_flight",
              f"fa_ready={fa_ready} fb_ready={fb_ready} live={both_live}")
        check(fa_pend[0] and fb_pend[0], "real_abnormal_inflight_barrier_pending",
              f"fa={fa_pend} fb={fb_pend}")
        print(f"BARRIER_COUNTS stage=abnormal failA={fa_pend[1]} holdB={fb_pend[1]}")
        fb_pre_sv = read_text(cfg_fb.sv_log)
        fb_pre_uart = read_text(cfg_fb.uart_log)
        fb_pre_snap = {str(p): sha(p) for p in (cfg_fb.bridge_path, cfg_fb.ram_path,
                                                cfg_fb.qemu_log, cfg_fb.sv_log,
                                                cfg_fb.uart_log, cfg_fb.manifest_path)}
        t_abn_barrier = event("abnormal", "both_inflight_barrier",
                              f"failA={fa_pend[1]} holdB={fb_pend[1]}")
        qpid = inst_fa.qemu_child()
        if qpid is None:
            raise RuntimeError("could not locate QEMU child of failA")
        os.kill(qpid, signal.SIGKILL)
        t_kill = event("abnormal", "failA_qemu_sigkill", f"qpid={qpid}")
        fa_rc, fa_meta = inst_fa.wait(20)
        t_a_exit = event("abnormal", "failA_supervisor_exited", f"rc={fa_rc}")
        fa_pids = list(fa_meta.get("pids", {}).values())
        a_pids_dead = all(not proc_alive(pid) for pid in fa_pids)
        fb_alive_before_release = (inst_fb.proc.poll() is None and
                                   inst_fb.qemu_child() is not None)
        fb_pre_progress = (not any(m in read_text(cfg_fb.sv_log) for m in (
            "AXI_SOC_TEST: PASS", "VCORE_FINISH", "AXI_SOC_INFLIGHT_RELEASED",
            "AXI_SOC_BARRIER_DELTA")) and
            "GUEST_AXI2_BIDIR_PASS" not in read_text(cfg_fb.uart_log))
        fa_failed = (fa_rc != 0 and fa_meta.get("status") == "FAIL" and
                     fa_meta.get("reason") == "qemu_error" and
                     fa_meta.get("group_cleanup", {}).get("sv", {}).get("cleanup_ok") is True and
                     fa_meta.get("group_cleanup", {}).get("qemu", {}).get("cleanup_ok") is True)
        fa_no_pass = ("AXI_SOC_TEST: PASS" not in read_text(cfg_fa.sv_log) and
                      "VCORE_FINISH" not in read_text(cfg_fa.sv_log) and
                      "AXI_SOC_INFLIGHT_RELEASED" not in read_text(cfg_fa.sv_log) and
                      "GUEST_AXI2_BIDIR_PASS" not in read_text(cfg_fa.uart_log) and
                      kv_line(read_text(cfg_fa.sv_log), "AXI_SOC_INFLIGHT_READY") is not None)
        check(fa_failed and a_pids_dead and fb_alive_before_release and
              fb_pre_progress and fa_no_pass and not gate_fa.exists(),
              "real_abnormal_a_exited_before_b_release",
              f"fa_failed={fa_failed} dead={a_pids_dead} fb_alive={fb_alive_before_release} "
              f"fb_pre_progress={fb_pre_progress} fa_no_pass={fa_no_pass} "
              f"gate_fa={gate_fa.exists()} fa_meta={fa_meta}")
        # Only after failA supervisor + pids are gone do we release holdB.
        inst_fb.release()
        t_b_release = event("abnormal", "holdB_gate_released")
        fb_rc, fb_meta = inst_fb.wait(40)
        t_b_pass = event("abnormal", "holdB_supervisor_exited",
                         f"rc={fb_rc} status={fb_meta.get('status')}")
        fb_post = post_release_ok(cfg_fb, 0xCCCCCCCC, "SIG_HOLD_B",
                                  fb_pre_sv, fb_pre_uart)
        fb_passed = (fb_rc == 0 and fb_meta.get("status") == "PASS" and
                     "AXI_SOC_TEST: PASS" in read_text(cfg_fb.sv_log) and
                     "GUEST_AXI2_BIDIR_PASS" in read_text(cfg_fb.uart_log) and
                     "result=0xcccccccc" in read_text(cfg_fb.sv_log))
        check(fb_passed and fb_post[0], "real_abnormal_one_instance_other_continues",
              f"fb={fb_rc}/{fb_meta} post={fb_post}")
        check(fb_post[0], "real_abnormal_b_post_release_progress",
              f"post={fb_post}")
        print(f"POST_RELEASE stage=abnormal holdB={fb_post[1]}")
        order_ok = (t_abn_barrier < t_kill <= t_a_exit <= t_b_release < t_b_pass)
        check(order_ok, "real_abnormal_event_order",
              f"barrier={t_abn_barrier} kill={t_kill} a_exit={t_a_exit} "
              f"release={t_b_release} b_pass={t_b_pass}")
        fb_snap = {str(p): sha(p) for p in (cfg_fb.bridge_path, cfg_fb.ram_path,
                                            cfg_fb.qemu_log, cfg_fb.sv_log,
                                            cfg_fb.uart_log, cfg_fb.manifest_path)}
        # Owner of failed instance exits: release its locks, then offline
        # cleanup verifies identities and removes only failed instance resources.
        cfg_fa._close_socket()
        cfg_fa._release_locks()
        fa_clean = axi_instance.cleanup_from_manifest(cfg_fa.manifest_path)
        fa_restarted_root = fa_root
        check(fa_clean.get("status") == "CLEANED" and
              not cfg_fa.base_dir.exists() and
              all(sha(p) == h for p, h in fb_snap.items()),
              "real_abnormal_failed_instance_cleanup_other_intact",
              f"fa_clean={fa_clean}")

        # Restart failed instance with a new signature/guest result.
        cfg_fa2 = axi_instance.InstanceConfig.build("failA", fa_restarted_root,
                                                    signature="SIG_FAIL_A2")
        cfg_fa2.initialize(signature="SIG_FAIL_A2")
        configs.append(cfg_fa2)
        inst_fa2 = RealInstance(fa_restarted_root, "failA", "SIG_FAIL_A2", cfg_fa2,
                                build["guests"]["A2"], 0xFFFFFFFF, build)
        inst_fa2.start()
        instances.append(inst_fa2)
        fa2_rc, fa2_meta = inst_fa2.wait(30)
        fa2_sv = read_text(cfg_fa2.sv_log)
        fa2_uart = read_text(cfg_fa2.uart_log)
        fa2_ok = (fa2_rc == 0 and fa2_meta.get("status") == "PASS" and
                  "result=0xffffffff" in fa2_sv and "GUEST_AXI2_BIDIR_PASS" in fa2_uart and
                  f"GUEST_AXI18_SIG=0x{a_sig_hex('SIG_FAIL_A2')}" in fa2_uart and
                  all(sha(p) == h for p, h in fb_snap.items()))
        check(fa2_ok, "real_abnormal_restart_new_signature_other_intact",
              f"fa2={fa2_rc}/{fa2_meta} fb_snap_ok={all(sha(p)==h for p,h in fb_snap.items())}")
        fa2_clean = cfg_fa2.cleanup()
        fb_clean = cfg_fb.cleanup()
        check(fa2_clean.get("status") == "CLEANED" and
              fb_clean.get("status") == "CLEANED" and
              not cfg_fa2.base_dir.exists() and not cfg_fb.base_dir.exists(),
              "real_abnormal_final_cleanup", f"fa2={fa2_clean} fb={fb_clean}")
    except Exception as exc:
        import traceback
        traceback.print_exc()
        errors.append(f"exception: {exc}")
    finally:
        for inst in instances:
            inst.close()
        for cfg in configs:
            try:
                cfg._close_socket()
                cfg._release_locks()
            except Exception:
                pass
        shutil.rmtree(tmp, ignore_errors=True)

    print(f"AXI18_REAL_MULTI_TEST: {'PASS' if not errors else 'FAIL'} checks={len(checks)} errors={len(errors)}")
    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        return 1
    return 0


def a_sig_hex(signature):
    m = {
        "SIGA_REAL_1": "A18A0001",
        "SIGB_REAL_2": "A18B0002",
        "SIG_FAIL_A": "A18A0001",
        "SIG_HOLD_B": "A18B0002",
        "SIG_FAIL_A2": "A18A1003",
    }
    return m.get(signature, hashlib.sha256(signature.encode()).hexdigest()[:8].upper())


if __name__ == "__main__":
    sys.exit(main())

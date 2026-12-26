#!/usr/bin/env python3
"""PLAT-03 directed QEMU axi-proxy IRQ sampler/BH race test.
Default observer=off, 2 vCPUs concurrently issue MMIO while QEMU IRQ timer/BH
runs; checks exact IRQ count (no duplicate/dropped), final level low and
GIC clear/re-enable/re-arm state."""
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SIM = HERE.parent
REPO = SIM.parent


def run_cmd(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        print("CMD FAIL:", " ".join(map(str, cmd)), file=sys.stderr)
        print(r.stdout[-4000:], r.stderr[-4000:], file=sys.stderr)
        raise SystemExit(1)
    return r


def wait_log(path, needles, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if path.exists():
            txt = path.read_text(errors="replace")
            if all(n in txt for n in needles):
                return txt
            if "IRQ_RACE_FAIL" in txt or "UNEXPECTED_EXCEPTION" in txt:
                return txt
        time.sleep(0.05)
    return path.read_text(errors="replace") if path.exists() else ""


def main():
    env = os.environ.copy()
    env.setdefault("QEMU_BIN", str(REPO / "build/qemu/build/qemu-system-aarch64"))
    qemu_bin = Path(env["QEMU_BIN"])
    cc = env.get("CC_A64", "clang")
    ld = env.get("LD_LLD", "ld.lld")
    if not qemu_bin.exists():
        print("QEMU_IRQ_RACE_TEST: FAIL missing QEMU_BIN", file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix="hdvp-irq-race-") as td:
        td = Path(td)
        guest_c = td / "guest.o"
        start_c = td / "start.o"
        vec_c = td / "vectors.o"
        smp_c = td / "smp.o"
        guest = td / "guest.elf"
        for src, out in ((SIM / "guest/start.S", start_c),
                         (SIM / "guest/vectors.S", vec_c),
                         (SIM / "guest/irq_race_smp.S", smp_c),
                         (SIM / "guest/irq_race_test.c", guest_c)):
            cmd = [cc, "--target=aarch64-none-elf", "-mstrict-align",
                   "-ffreestanding", "-nostdlib", "-O2",
                   "-fno-stack-protector", "-mgeneral-regs-only",
                   "-I" + str(REPO / "shared"), "-I" + str(SIM / "guest"),
                   "-c", str(src), "-o", str(out)]
            run_cmd(cmd)
        run_cmd([ld, "-T", str(SIM / "guest/link.ld"), "-o", str(guest),
                 str(start_c), str(vec_c), str(smp_c), str(guest_c)])
        resp = td / "irq_race_responder"
        run_cmd(["cc", "-std=gnu11", "-O2", "-Wall", "-Wextra",
                 "-I" + str(REPO / "shared"), "-I" + str(SIM / "bridge"),
                 str(SIM / "tests/irq_race_responder.c"),
                 str(SIM / "bridge/dpi_bridge.c"), "-o", str(resp)])
        shm = td / "bridge.shm"
        uart = td / "uart.log"
        resp_log = td / "responder.log"
        qemu_log = td / "qemu.log"
        resp_out = open(resp_log, "w")
        proc_r = subprocess.Popen([str(resp), str(shm)], stdout=resp_out,
                                  stderr=subprocess.STDOUT)
        qemu = None
        ok = False
        try:
            rtxt = wait_log(resp_log, ["IRQ_RACE_RESPONDER_READY"], 5)
            if "IRQ_RACE_RESPONDER_READY" not in rtxt:
                raise RuntimeError("responder not ready: " + rtxt)
            cmd = [str(qemu_bin),
                   "-machine", "virt,uvm-proxy=on,gic-version=3",
                   "-cpu", "cortex-a57", "-smp", "2", "-m", "256",
                   "-global", "axi-proxy.irq-line=56",
                   "-accel", "tcg,thread=multi",
                   "-display", "none", "-monitor", "none",
                   "-kernel", str(guest),
                   "-serial", "file:" + str(uart),
                   "-global", "axi-proxy.shm-path=" + str(shm)]
            qlog = open(qemu_log, "w")
            qemu = subprocess.Popen(cmd, stdout=qlog, stderr=subprocess.STDOUT)
            utxt = wait_log(uart, ["IRQ_RACE_PASS"], 25)
            time.sleep(0.2)
            rtxt = resp_log.read_text(errors="replace") if resp_log.exists() else ""
            utxt = uart.read_text(errors="replace") if uart.exists() else utxt
            glines = [l for l in utxt.splitlines() if l.startswith("IRQ_RACE_")]
            if (len([l for l in glines if "IRQ_RACE_PASS" in l]) == 1 and
                    all("FAIL" not in l and "UNEXPECTED" not in l for l in glines) and
                    "IRQ_RACE_RESPONDER: PASS" in rtxt):
                # Check exact rounds: 12 rounds + 1 rearm = 13.
                import re
                m = re.search(r"IRQ_RACE_RESPONDER: PASS high=(\d+) low=(\d+) reads=(\d+) final=(\d+)", rtxt)
                if m and int(m.group(1)) == 13 and int(m.group(2)) == 13 and int(m.group(4)) == 0:
                    ok = True
                else:
                    print("IRQ_RACE_TEST: bad responder counts/level: " + rtxt, file=sys.stderr)
            if not ok:
                print("--- uart ---\n" + utxt, file=sys.stderr)
                print("--- responder ---\n" + rtxt, file=sys.stderr)
                print("--- qemu ---\n" + (qemu_log.read_text(errors="replace")[-3000:]
                                          if qemu_log.exists() else ""), file=sys.stderr)
        except Exception as e:
            print(f"IRQ_RACE_TEST: exception: {e}", file=sys.stderr)
        finally:
            if qemu is not None and qemu.poll() is None:
                qemu.terminate()
                try:
                    qemu.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    qemu.kill()
            try:
                proc_r.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc_r.kill()
            resp_out.close()
            try:
                shm.unlink()
            except FileNotFoundError:
                pass
        if not ok:
            print("QEMU_IRQ_RACE_TEST: FAIL", file=sys.stderr)
            return 1
        print("QEMU_IRQ_RACE_TEST: PASS observer=off smp=2 rounds=13 "
              "no_duplicate_or_dropped_irq final_level=0 gic_rearm=PASS")
        return 0


if __name__ == "__main__":
    sys.exit(main())

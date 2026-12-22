# Performance benchmark cases

Runner: `python3 perf/run_perf.py --case <perf_bridge|perf_rtl|perf_mmio|perf_dma|all>`

Design rules:
- fixed workload, self-terminating (no sleep/kill timing);
- per-run unique `/dev/shm` + log directory (parallel-safe);
- separate `simv` / peer CPU via `wait4` rusage, median/IQR/CV reported;
- samples invalidated unless transaction count / finish code checks pass;
- default fast mode: no time sync / `-icount`.

Cases:
- `perf_bridge` (P1): C mock producer + minimal SV tb, `--txns N` (default 100k).
  Exercises ABI v2 ring/DPI poll/rsp path without QEMU/UVM/RTL.
- `perf_rtl` (P2): standalone `simv_ddr` fixed DDR burst test (self-terminating).
- `perf_mmio` (P3): bare-metal guest fixed write+readback loop (`--mmio-iters N`,
  default 10k, expected txns = 2*N+1 including debug finish write) over
  QEMU + `simv` + `regbank_dut`; `dpi_bridge.sv` debug page at offset 0xF000
  (`+0x04` finish) lets UVM drop objection cleanly.
- `perf_dma` (P4): OpenTitan DMA guest fixed `--dma-iters` x `--dma-size` bytes
  copies (default 4 x 4096B = 16 KiB) + data verify + dma_done IRQ;
  expected txns = 20*iters + 1; unique shm + shared RAM file per run.

Functional regression runner: `python3 tests/run_tests.py` (cases ABI-SELFTEST-01,
ABI-ORDER-01, RTL-DDR-01, M2-SMOKE-01, GUEST-SMOKE-01, IRQ-SMOKE-01,
DDR-SHARE-01, DMA-SMOKE-01; JSON + failure logs under `tests/results/`).

Examples:
```bash
source ~/eda/env.sh
cd ~/uvm-qemu-cosim-full/sim
make perf-run                         # build + run all with defaults
python3 perf/run_perf.py --case perf_mmio --runs 10 --mmio-iters 10000 \
    --json perf/results/mmio-$(date +%Y%m%d-%H%M%S).json
```

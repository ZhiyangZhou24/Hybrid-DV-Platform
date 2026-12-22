# OpenTitan DMA feasibility prototype

These files are the standalone VCS prototype used to evaluate integrating the
OpenTitan `hw/ip/dma` IP as a DUT into the QEMU+UVM co-simulation platform.

- `rtl_files.txt` — 48 OpenTitan RTL files needed to compile `hw/ip/dma`
  (paths relative to the OpenTitan repo root; commit `7433c2bb5a488b...` on
  `master`, see `../../REPOS.md` / top-level `REPOS.md`).
- `dma_csr_tb.sv` — TL-UL CSR master (with `tlul_cmd_intg_gen`) reading reset
  values and writing/reading `SRC_ADDR_LO`.
- `dma_copy_tb.sv` — full memory-to-memory copy prototype: TL-UL CSR master +
  4 KiB TL-UL memory responder (with `tlul_rsp_intg_gen`) + DMA tie-offs
  (`host_tl_h` used with default ASID 0x7, `ctn`/`sys` tied off) + IRQ check.

Run:

```bash
OT_DIR=/path/to/opentitan ./run_proto.sh
```

Requires VCS (`vcs`) with `-assert svaext` support (tested with
O-2018.09-SP2). Expected output ends with `CSR TEST PASS` and
`DMA COPY TEST PASS`.

Key findings (see `../../docs/opentitan-dma-eval.md` for the full evaluation):

- `dma_reg_top` unconditionally instantiates `tlul_cmd_intg_chk`, so the CSR
  master must generate valid `a_user.cmd_intg` / `a_user.data_intg`
  (`tlul_cmd_intg_gen #(.EnableDataIntgGen(1))`).
- DMA master ports (`tlul_adapter_host`) check response integrity
  (`tlul_rsp_intg_chk`), so the memory responder must generate valid
  `d_user.rsp_intg` / `d_user.data_intg` (`tlul_rsp_intg_gen`).
- Interrupts are Status-type: `INTR_STATE` (0x0) is RO; clear the root cause
  via `STATUS` (0x50) W1C bits (done=bit1, error=bit3, chunk_done=bit5), then
  the IRQ line deasserts.
- DMA requires `ENABLED_MEMORY_RANGE_BASE` (0x24), `..._LIMIT` (0x28),
  `RANGE_VALID` (0x2c) = 1, non-zero total/chunk sizes, aligned addresses for
  the selected transfer width.

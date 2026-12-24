#!/usr/bin/env python3
"""AXI-18/H01 multi-instance isolation regression.

Covers: per-instance bridge/RAM/log/socket config consistency with QEMU/SV
arguments; parallel instances with distinct data signatures; same-name and
same-path conflict rejection without touching active files; cleanup conflict
while active; abnormal SIGKILL + other instance unaffected + restart/reset;
cleanup-from-manifest only removing its own files.
"""
import hashlib
import json
import os
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
sys.path.insert(0, str(SCRIPTS))
import axi_instance  # noqa: E402
import hdvsoc_platform  # noqa: E402

HOLDER = REPO / "sim/tests/axi18_instance_holder.py"
CLI = SCRIPTS / "axi_instance.py"


def sha_file(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def wait_ready(proc, ready_file, timeout=5.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if ready_file.exists():
            try:
                data = json.loads(ready_file.read_text())
                if data.get("status") == "ready":
                    return data
            except Exception:
                pass
        if proc.poll() is not None:
            raise RuntimeError(f"holder exited early rc={proc.returncode}")
        time.sleep(0.01)
    raise RuntimeError("timeout waiting holder ready")


def stop_holder(proc, ready_file, timeout=5.0):
    stop = ready_file.with_suffix(ready_file.suffix + ".stop")
    done = ready_file.with_suffix(ready_file.suffix + ".done")
    stop.write_text("1\n")
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if proc.poll() is not None:
            break
        time.sleep(0.01)
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=2)
        raise RuntimeError("holder did not stop cleanly")
    if proc.returncode != 0:
        raise RuntimeError(f"holder stop rc={proc.returncode}")
    if not done.exists():
        raise RuntimeError("holder did not report clean done")


def start_holder(root, name, sig, extra=None):
    ready = root / f"ready-{name}-{time.time_ns()}.json"
    args = [sys.executable, str(HOLDER), "--name", name, "--root", str(root),
            "--signature", sig, "--ready-file", str(ready)]
    if extra:
        args += extra
    proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True)
    data = wait_ready(proc, ready)
    return proc, ready, data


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

    procs = []
    tmp = Path(tempfile.mkdtemp(prefix="hdvp-axi18-"))
    try:
        root = tmp / "run"
        root.mkdir()

        # 1. Config generation / QEMU+SV consistency and input rejection.
        cfg_a = axi_instance.InstanceConfig.build("instA", root, signature="SIGA")
        cfg_b = axi_instance.InstanceConfig.build("instB", root, signature="SIGB")
        paths_a = [cfg_a.bridge_path, cfg_a.ram_path, cfg_a.socket_path, cfg_a.log_dir]
        paths_b = [cfg_b.bridge_path, cfg_b.ram_path, cfg_b.socket_path, cfg_b.log_dir]
        map_sha = sha_file(hdvsoc_platform.MAP_PATH)
        env_a = cfg_a.to_env()
        qargs_a = " ".join(cfg_a.qemu_resource_args())
        sargs_a = " ".join(cfg_a.sv_plusargs())
        check(len(set(paths_a + paths_b)) == 8,
              "config_distinct_paths", f"A={paths_a} B={paths_b}")
        check(cfg_a.address_map_sha256 == map_sha and cfg_b.address_map_sha256 == map_sha and
              cfg_a.ram_base == 0x40000000 and cfg_a.ram_size == 0x10000000 and
              cfg_a.proxy_base == 0x0e000000 and cfg_a.proxy_size == 0x10000,
              "config_address_map_consistent", f"map_sha={cfg_a.address_map_sha256}")
        check(str(cfg_a.bridge_path) in qargs_a and str(cfg_a.ram_path) in qargs_a and
              str(cfg_a.bridge_path) in sargs_a and str(cfg_a.ram_path) in sargs_a and
              env_a["AXI18_BRIDGE"] == str(cfg_a.bridge_path) and
              env_a["AXI18_RAM"] == str(cfg_a.ram_path) and
              env_a["DPI_SHM"] == str(cfg_a.bridge_path) and
              env_a["DPI_RAM"] == str(cfg_a.ram_path) and
              str(cfg_a.socket_path) in env_a["AXI18_SOCKET"],
              "config_qemu_sv_same_source", f"qargs={qargs_a} sargs={sargs_a}")
        bad_name_ok = True
        for bad in ("", "../x", "a/b", ".hidden", "bad name"):
            try:
                axi_instance.InstanceConfig.build(bad, root)
                bad_name_ok = False
            except axi_instance.InstanceError:
                pass
        check(bad_name_ok, "config_bad_name_rejected", "traversal/empty/space names accepted")
        dup_ok = False
        try:
            axi_instance.InstanceConfig.build(
                "dup", root, bridge=root / "same.bin", ram=root / "same.bin")
        except axi_instance.InstanceError:
            dup_ok = True
        check(dup_ok, "config_duplicate_path_rejected", "bridge==ram accepted")

        # 2. Parallel two instances with distinct signatures (QEMU/SV config
        #    paths + bridge/RAM/log/socket contents).
        pa, ra, da = start_holder(root, "instA", "SIGA_001")
        procs.append(pa)
        pb, rb, db = start_holder(root, "instB", "SIGB_002")
        procs.append(pb)
        ca = axi_instance.InstanceConfig.from_dict(da["config"])
        cb = axi_instance.InstanceConfig.from_dict(db["config"])
        ba, bb = Path(ca.bridge_path).read_bytes(), Path(cb.bridge_path).read_bytes()
        ram_sig_a = Path(ca.ram_path).read_bytes()[:8]
        ram_sig_b = Path(cb.ram_path).read_bytes()[:8]
        tail_a = Path(ca.ram_path).read_bytes()[-8:]
        payload_a = da["manifest"]["signature_hex"]
        payload_b = db["manifest"]["signature_hex"]
        check(pa.poll() is None and pb.poll() is None and ca.name == "instA" and cb.name == "instB" and
              ca.bridge_path != cb.bridge_path and ca.ram_path != cb.ram_path and
              ca.socket_path != cb.socket_path and ca.log_dir != cb.log_dir and
              b"SIGA_001" in ba and b"SIGB_002" in bb and
              ram_sig_a.hex() == payload_a and tail_a.hex() == payload_a and
              ram_sig_b.hex() == payload_b and
              stat.S_ISSOCK(os.stat(ca.socket_path).st_mode) and
              stat.S_ISSOCK(os.stat(cb.socket_path).st_mode) and
              "SIGA_001" in Path(ca.qemu_log).read_text() and
              "SIGB_002" in Path(cb.sv_log).read_text(),
              "parallel_instances_distinct_signatures", f"sigma_a={ba[:80]} sigma_b={bb[:80]}")
        # Snapshot active A/B files before conflict attempts.
        snap_a = {str(p): sha_file(p) for p in (ca.bridge_path, ca.ram_path, ca.qemu_log, ca.manifest_path)}
        snap_b = {str(p): sha_file(p) for p in (cb.bridge_path, cb.ram_path, cb.qemu_log, cb.manifest_path)}

        # 3. Same-name conflict rejected (different paths), A untouched/alive.
        conflict_same_name = False
        try:
            cfg2 = axi_instance.InstanceConfig.build(
                "instA", root, bridge=root / "altA" / "bridge.shm",
                ram=root / "altA" / "ram.bin", socket_path=root / "altA" / "s.sock",
                log_dir=root / "altA" / "logs")
            cfg2.initialize(signature="ALT")
        except axi_instance.InstanceConflict as exc:
            conflict_same_name = "instA" in str(exc)
        check(conflict_same_name and pa.poll() is None and
              not (root / "altA").exists() and
              all(sha_file(p) == h for p, h in snap_a.items()),
              "same_name_conflict_rejected", "same name accepted or active A modified")

        # 4. Same bridge / RAM / socket / log_dir path conflict rejected with
        #    distinct names; active A unchanged, second's paths not created.
        path_conflicts = []
        for kind, kw in (
            ("bridge", {"bridge": ca.bridge_path}),
            ("ram", {"ram": ca.ram_path}),
            ("socket", {"socket_path": ca.socket_path}),
            ("log_dir", {"log_dir": ca.log_dir}),
        ):
            name2 = f"conf_{kind}"
            rejected = False
            try:
                c2 = axi_instance.InstanceConfig.build(name2, root, **kw)
                c2.initialize(signature="CONFLICT")
            except axi_instance.InstanceConflict:
                rejected = True
            path_conflicts.append((kind, rejected and not (root / name2).exists()))
        check(all(ok for _, ok in path_conflicts) and pa.poll() is None and
              all(sha_file(p) == h for p, h in snap_a.items()),
              "same_path_conflicts_rejected", f"details={path_conflicts}")

        # 5. Cleanup conflict while active rejected via CLI and library.
        rc = subprocess.run([sys.executable, str(CLI), "cleanup", "--manifest", str(ca.manifest_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        check(rc.returncode == 3 and "CONFLICT" in rc.stderr and pa.poll() is None and
              all(sha_file(p) == h for p, h in snap_a.items()),
              "cleanup_active_conflict_rejected", f"rc={rc.returncode} err={rc.stderr}")

        # 6. Parallel cleanup: clean B only; A stays alive/data intact.
        stop_holder(pb, rb)
        procs.remove(pb)
        check(not Path(cb.bridge_path).exists() and not Path(cb.ram_path).exists() and
              not Path(cb.socket_path).exists() and not Path(cb.log_dir).exists() and
              pa.poll() is None and all(sha_file(p) == h for p, h in snap_a.items()),
              "cleanup_only_own_instance", "B cleanup touched A or left B files")

        # 7. Abnormal SIGKILL of a new B-like instance; A remains unaffected;
        #    manifest cleanup succeeds only after lock release.
        pc, rcpath, dc = start_holder(root, "instC", "SIGC_003")
        procs.append(pc)
        cc = axi_instance.InstanceConfig.from_dict(dc["config"])
        snap_a2 = {str(p): sha_file(p) for p in (ca.bridge_path, ca.ram_path, ca.qemu_log, ca.manifest_path)}
        os.kill(pc.pid, signal.SIGKILL)
        pc.wait(timeout=3)
        procs.remove(pc)
        check(pa.poll() is None and all(sha_file(p) == h for p, h in snap_a2.items()) and
              cc.bridge_path.exists() and cc.ram_path.exists() and cc.socket_path.exists(),
              "abnormal_exit_other_instance_unaffected",
              "active A changed or crashed C stale files missing")
        rc = subprocess.run([sys.executable, str(CLI), "cleanup", "--manifest", str(cc.manifest_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        check(rc.returncode == 0 and "CLEANED" in rc.stdout and
              not cc.bridge_path.exists() and not cc.ram_path.exists() and
              not cc.socket_path.exists() and not cc.manifest_path.exists() and
              pa.poll() is None and all(sha_file(p) == h for p, h in snap_a2.items()),
              "abnormal_exit_cleanup_only_own", f"rc={rc.returncode} out={rc.stdout} err={rc.stderr}")

        # 8. Restart after abnormal exit with stale files: make new C' stale,
        #    SIGKILL without cleanup, restart with new signature; old stale
        #    bridge/RAM/socket are reset after lock acquire; A unaffected.
        pd, rdpath, dd = start_holder(root, "instD", "SIGD_004")
        procs.append(pd)
        cd = axi_instance.InstanceConfig.from_dict(dd["config"])
        stop_holder(pd, rdpath)  # clean stop to remove then leave stale via kill path below
        procs.remove(pd)
        # Create stale files by initializing a short-lived holder and SIGKILL.
        pe, repath, de = start_holder(root, "instD", "SIGD_OLD")
        procs.append(pe)
        ce = axi_instance.InstanceConfig.from_dict(de["config"])
        os.kill(pe.pid, signal.SIGKILL)
        pe.wait(timeout=3)
        procs.remove(pe)
        check(ce.bridge_path.exists() and ce.socket_path.exists() and
              b"SIGD_OLD" in ce.bridge_path.read_bytes() and pa.poll() is None,
              "abnormal_stale_files_and_other_ready", "stale files missing or A affected")
        pf, rfpath, df = start_holder(root, "instD", "SIGD_NEW")
        procs.append(pf)
        cf = axi_instance.InstanceConfig.from_dict(df["config"])
        check(pf.poll() is None and b"SIGD_NEW" in cf.bridge_path.read_bytes() and
              b"SIGD_OLD" not in cf.bridge_path.read_bytes() and
              cf.ram_path.read_bytes()[:8].hex() == df["manifest"]["signature_hex"] and
              stat.S_ISSOCK(os.stat(cf.socket_path).st_mode) and
              pa.poll() is None and all(sha_file(p) == h for p, h in snap_a2.items()),
              "abnormal_restart_resets_own_stale", "restart retained stale data or touched A")
        stop_holder(pf, rfpath)
        procs.remove(pf)
        check(not cf.bridge_path.exists() and not cf.ram_path.exists() and
              not cf.socket_path.exists() and pa.poll() is None and
              all(sha_file(p) == h for p, h in snap_a2.items()),
              "restart_instance_clean_stop", "restart cleanup touched A or left files")

        # 9. Stop A cleanly; all its owned resources removed.
        stop_holder(pa, ra)
        procs.remove(pa)
        check(not ca.bridge_path.exists() and not ca.ram_path.exists() and
              not ca.socket_path.exists() and not ca.log_dir.exists() and
              not ca.manifest_path.exists(),
              "final_cleanup_a", "A owned files remain after clean stop")

        # 11. CORE-R3-01: unified global path lock namespace across roots.
        #     A active in root1 must conflict with B in root2 using any A path,
        #     without modifying A; after A stops the same path is reusable.
        cross1 = tmp / "cross1"; cross2 = tmp / "cross2"
        cross1.mkdir(); cross2.mkdir()
        pxa, rxa, dxa = start_holder(cross1, "xrootA", "XROOT_A")
        procs.append(pxa)
        cxa = axi_instance.InstanceConfig.from_dict(dxa["config"])
        snap_xa = {str(p): sha_file(p) for p in
                   (cxa.bridge_path, cxa.ram_path, cxa.qemu_log, cxa.sv_log,
                    cxa.uart_log, cxa.manifest_path)}
        xa_aux = cxa.aux_paths()
        cross_conflicts = [
            ("bridge", {"bridge": cxa.bridge_path}),
            ("ram", {"ram": cxa.ram_path}),
            ("socket", {"socket_path": cxa.socket_path}),
            ("log_dir", {"log_dir": cxa.log_dir}),
            ("qemu_log", {"bridge": cxa.qemu_log}),
            ("manifest", {"bridge": cxa.manifest_path}),
            ("manifest_stage", {"bridge": xa_aux["manifest"]["stage"]}),
            ("bridge_backup", {"bridge": xa_aux["bridge"]["backup"]}),
        ]
        cross_results = []
        for label, kw in cross_conflicts:
            n2 = f"xrootB_{label}"
            rejected = False
            try:
                c2 = axi_instance.InstanceConfig.build(n2, cross2, **kw)
                c2.initialize(signature="XB")
            except axi_instance.InstanceConflict:
                rejected = True
            cross_results.append((label, rejected and not (cross2 / n2).exists()))
        # Same name in a different root also conflicts via global name lock.
        same_name_cross = False
        try:
            c2 = axi_instance.InstanceConfig.build("xrootA", cross2)
            c2.initialize(signature="XB")
        except axi_instance.InstanceConflict as exc:
            same_name_cross = "xrootA" in str(exc)
        shared_lock = (cxa.lock_dir ==
                       axi_instance.InstanceConfig.build("probe", cross2).lock_dir)
        check(all(ok for _, ok in cross_results) and same_name_cross and
              pxa.poll() is None and all(sha_file(p) == h for p, h in snap_xa.items()) and
              shared_lock,
              "r3_01_cross_root_conflicts_rejected",
              f"results={cross_results} same_name={same_name_cross} lock_shared={shared_lock}")
        check(shared_lock, "r3_01_global_lock_namespace_shared", f"lock_dir={cxa.lock_dir}")
        stop_holder(pxa, rxa)
        procs.remove(pxa)
        # After A is gone, B may acquire/reuse the previously conflicting path.
        reuse_ok = False
        try:
            c2 = axi_instance.InstanceConfig.build("xrootB_reuse", cross2,
                                                   bridge=cxa.bridge_path)
            c2.initialize(signature="REUSE")
            reuse_ok = c2.bridge_path.exists() and b"REUSE" in c2.bridge_path.read_bytes()
            c2.cleanup()
            reuse_ok = reuse_ok and not c2.bridge_path.exists()
        except Exception as exc:
            errors.append(f"r3_01_cross_root_reuse: {exc}")
        check(reuse_ok, "r3_01_cross_root_retry_after_release", "retry after release failed")

        # 12. CORE-R3-02: complete resource inventory (logs, manifest, temp,
        #     backup) and path alias conflict checks before any writes.
        root2 = tmp / "paths"; root2.mkdir()
        ppa, rpa, dpa = start_holder(root2, "pathA", "PATHA")
        procs.append(ppa)
        cpa = axi_instance.InstanceConfig.from_dict(dpa["config"])
        apaux = cpa.aux_paths()
        snap_pa = {str(p): sha_file(p) for p in
                   (cpa.bridge_path, cpa.ram_path, cpa.qemu_log,
                    cpa.sv_log, cpa.uart_log, cpa.manifest_path)}
        inventory_conflicts = [
            ("qemu_log", {"bridge": cpa.qemu_log}),
            ("sv_log", {"bridge": cpa.sv_log}),
            ("uart_log", {"bridge": cpa.uart_log}),
            ("manifest", {"bridge": cpa.manifest_path}),
            ("manifest_stage", {"bridge": apaux["manifest"]["stage"]}),
            ("manifest_backup", {"bridge": apaux["manifest"]["backup"]}),
            ("log_dir", {"log_dir": cpa.log_dir}),
            ("base_dir", {"log_dir": cpa.manifest_path.parent}),
        ]
        inv_results = []
        for label, kw in inventory_conflicts:
            n2 = f"pathB_{label}"
            rejected = False
            try:
                c2 = axi_instance.InstanceConfig.build(n2, root2, **kw)
                c2.initialize(signature="PB")
            except axi_instance.InstanceConflict:
                rejected = True
            inv_results.append((label, rejected and not (root2 / n2).exists()))
        check(all(ok for _, ok in inv_results) and ppa.poll() is None and
              stat.S_ISSOCK(os.stat(cpa.socket_path).st_mode) and
              all(sha_file(p) == h for p, h in snap_pa.items()),
              "r3_02_complete_inventory_conflicts_rejected",
              f"results={inv_results}")

        # Self-conflict configs (bridge/ram/socket/logs/manifest/temp/dirs).
        cfg_self = axi_instance.InstanceConfig.build("selfCfg", root2)
        self_aux = cfg_self.aux_paths()
        self_cases = [
            ("qemu_log", {"bridge": cfg_self.qemu_log}),
            ("sv_log", {"bridge": cfg_self.sv_log}),
            ("uart_log", {"bridge": cfg_self.uart_log}),
            ("manifest", {"bridge": cfg_self.manifest_path}),
            ("manifest_stage", {"bridge": self_aux["manifest"]["stage"]}),
            ("manifest_backup", {"bridge": self_aux["manifest"]["backup"]}),
            ("bridge_stage", {"ram": self_aux["bridge"]["stage"]}),
            ("ram_backup", {"socket_path": self_aux["ram"]["backup"]}),
            ("log_dir_eq_base", {"log_dir": cfg_self.base_dir}),
            ("log_dir_eq_manifest", {"log_dir": cfg_self.manifest_path}),
            ("bridge_eq_ram", {"bridge": cfg_self.ram_path}),
            ("socket_eq_bridge", {"socket_path": cfg_self.bridge_path}),
            ("bridge_in_log_dir", {"bridge": cfg_self.log_dir / "extra.shm"}),
        ]
        self_results = []
        for label, kw in self_cases:
            rejected = False
            try:
                axi_instance.InstanceConfig.build("selfCfg", root2, **kw)
            except (axi_instance.InstanceError, axi_instance.InstanceConflict):
                rejected = True
            self_results.append((label, rejected))
        check(all(ok for _, ok in self_results) and not (root2 / "selfCfg").exists(),
              "r3_02_self_conflicts_rejected_before_write", f"results={self_results}")
        # Reviewer exact C bridge=C/logs/qemu.log must fail at build time.
        reviewer_self = False
        try:
            c_c = axi_instance.InstanceConfig.build("reviewerC", root2)
            axi_instance.InstanceConfig.build(
                "reviewerC", root2, bridge=root2 / "reviewerC" / "logs" / "qemu.log")
        except (axi_instance.InstanceError, axi_instance.InstanceConflict):
            reviewer_self = True
        check(reviewer_self and not (root2 / "reviewerC").exists(),
              "r3_02_self_bridge_log_collision_rejected", "C bridge==own qemu_log accepted")

        # Path alias: symlink, relative .., and existing hardlink inode.
        alias_root = tmp / "alias"; alias_root.mkdir()
        (alias_root / "shared").write_bytes(b"alias-target")
        (alias_root / "link_to_shared").symlink_to(alias_root / "shared")
        alias_ok = True
        for label, kw in (
            ("symlink", {"bridge": alias_root / "link_to_shared",
                         "ram": alias_root / "shared"}),
            ("relative", {"bridge": alias_root / "sub" / ".." / "shared",
                          "ram": alias_root / "shared"}),
        ):
            try:
                axi_instance.InstanceConfig.build(f"al_{label}", alias_root, **kw)
                alias_ok = False
            except (axi_instance.InstanceError, axi_instance.InstanceConflict):
                pass
        hard1 = alias_root / "hard1"; hard2 = alias_root / "hard2"
        hard1.write_bytes(b"hardlink-target")
        os.link(hard1, hard2)
        try:
            axi_instance.InstanceConfig.build("al_hard", alias_root,
                                              bridge=hard1, ram=hard2)
            alias_ok = False
        except (axi_instance.InstanceError, axi_instance.InstanceConflict):
            pass
        check(alias_ok, "r3_02_path_aliases_rejected", "symlink/../hardlink alias accepted")
        # Hardlink alias to an ACTIVE instance caught by global inode lock.
        hard_alias = tmp / "hard_alias_to_A_bridge"
        os.link(cpa.bridge_path, hard_alias)
        hard_conflict = False
        try:
            c_ha = axi_instance.InstanceConfig.build(
                "hardA", tmp / "hardA_root", bridge=hard_alias)
            c_ha.initialize(signature="HA")
        except axi_instance.InstanceConflict:
            hard_conflict = True
        check(hard_conflict and ppa.poll() is None and
              sha_file(cpa.bridge_path) == snap_pa[str(cpa.bridge_path)],
              "r3_02_active_hardlink_alias_rejected", "hardlink to A bridge accepted")
        # Pre-existing temporary/staging path must be protected preflight.
        auxpre = tmp / "auxpre"; auxpre.mkdir()
        cfg_aux = axi_instance.InstanceConfig.build("auxpre", auxpre)
        stage_sentinel = cfg_aux.aux_paths()["bridge"]["stage"]
        stage_sentinel.parent.mkdir(parents=True, exist_ok=True)
        stage_sentinel.write_bytes(b"KEEP_TEMP_SENTINEL")
        aux_rejected = False
        try:
            cfg_aux.initialize(signature="AUX")
        except axi_instance.InstanceError:
            aux_rejected = True
        check(aux_rejected and stage_sentinel.read_bytes() == b"KEEP_TEMP_SENTINEL" and
              not cfg_aux.bridge_path.exists() and not cfg_aux.manifest_path.exists(),
              "r3_02_pre_existing_temp_path_protected", "pre-existing staging file modified")
        stage_sentinel.unlink()
        cfg_aux.initialize(signature="AUX_RETRY")
        cfg_aux.cleanup()
        check(not stage_sentinel.exists() and not cfg_aux.bridge_path.exists(),
              "r3_02_retry_after_temp_reject", "retry failed after removing temp sentinel")
        stop_holder(ppa, rpa)
        procs.remove(ppa)

        # 13. CORE-R3-03: pre-existing directory + sentinel RAM scenario and
        #     staged fault injection at every initialization phase.
        fail_root = tmp / "fail"; fail_root.mkdir()
        fbase = fail_root / "dirfail"; fbase.mkdir()
        (fbase / "logs").mkdir()
        (fbase / "bridge.shm").mkdir()
        ram_sentinel = b"RAM_SENTINEL_MUST_SURVIVE"
        (fbase / "ram.bin").write_bytes(ram_sentinel)
        cfg_fail = axi_instance.InstanceConfig.build("dirfail", fail_root)
        fail_rejected = False
        try:
            cfg_fail.initialize(signature="DIRFAIL")
        except axi_instance.InstanceError:
            fail_rejected = True
        check(fail_rejected and (fbase / "bridge.shm").is_dir() and
              (fbase / "ram.bin").read_bytes() == ram_sentinel and
              not (fbase / "instance.json").exists() and
              not (fbase / "bridge.sock").exists() and
              not any(p.name.startswith(".a18-") for p in fbase.rglob("*")),
              "r3_03_pre_existing_dir_preserves_ram_sentinel",
              "early failure deleted/modified pre-existing RAM sentinel")
        # Retry after removing the pre-existing directory succeeds.
        (fbase / "bridge.shm").rmdir()
        cfg_fail.initialize(signature="DIRFAIL_RETRY")
        check(b"DIRFAIL_RETRY" in cfg_fail.bridge_path.read_bytes() and
              cfg_fail.ram_path.read_bytes()[:8].hex() ==
              cfg_fail._manifest_payload()["signature_hex"],
              "r3_03_retry_after_dir_preflight", "retry after removing bridge dir failed")
        cfg_fail.cleanup()
        check(not fbase.exists(), "r3_03_retry_cleanup", "cleanup after retry left files")

        fault_points = [
            "preflight", "dirs_ready",
            "stage_bridge", "stage_ram", "stage_socket", "stage_qemu_log",
            "stage_sv_log", "stage_uart_log", "stage_manifest", "before_commit",
            "backup_bridge", "install_bridge", "lock_bridge",
            "backup_ram", "install_ram", "lock_ram",
            "backup_socket", "install_socket", "lock_socket",
            "backup_qemu_log", "install_qemu_log", "lock_qemu_log",
            "backup_sv_log", "install_sv_log", "lock_sv_log",
            "backup_uart_log", "install_uart_log", "lock_uart_log",
            "backup_manifest", "install_manifest", "lock_manifest",
            "after_commit",
        ]
        fault_results = []
        for idx, point in enumerate(fault_points):
            case_root = fail_root / f"fp{idx}"
            case_root.mkdir()
            name = f"fp{idx}"
            base = case_root / name
            base.mkdir(); (base / "logs").mkdir()
            sent = {}
            for rel, data in (
                ("bridge.shm", f"OLD_BRIDGE_{idx}".encode()),
                ("ram.bin", f"OLD_RAM_{idx}".encode()),
                ("bridge.sock", f"OLD_SOCK_{idx}".encode()),
                ("instance.json", f"OLD_MANIFEST_{idx}".encode()),
                ("logs/qemu.log", f"OLD_QEMU_{idx}".encode()),
                ("logs/sv.log", f"OLD_SV_{idx}".encode()),
                ("logs/uart.log", f"OLD_UART_{idx}".encode()),
            ):
                p = base / rel; p.write_bytes(data); sent[p] = data
            cfg = axi_instance.InstanceConfig.build(name, case_root)
            hit = []

            def inject(pt, target=point, seen=hit):
                if pt == target:
                    seen.append(pt)
                    raise RuntimeError(f"injected fault at {pt}")

            cfg._fault_hook = inject
            failed = False
            try:
                cfg.initialize(signature=f"FAULT_{idx}")
            except RuntimeError as exc:
                failed = f"injected fault at {point}" in str(exc) and hit == [point]
            except Exception:
                failed = False
            preserved = failed and all(p.exists() and p.read_bytes() == d
                                       for p, d in sent.items())
            no_aux = not any(p.name.startswith(".a18-") for p in case_root.rglob("*"))
            # Locks must be released: retry with same config object succeeds.
            retry_ok = False
            if preserved and no_aux:
                cfg._fault_hook = None
                try:
                    cfg.initialize(signature=f"RETRY_{idx}")
                    retry_ok = b"RETRY_" in cfg.bridge_path.read_bytes()
                    cfg.cleanup()
                    retry_ok = retry_ok and not base.exists()
                except Exception as exc:
                    errors.append(f"fault_retry_{point}: {exc}")
                    retry_ok = False
            fault_results.append((point, preserved, no_aux, retry_ok))
            if not (preserved and no_aux and retry_ok):
                print(f"FAULT_DETAIL {point}: preserved={preserved} no_aux={no_aux} retry={retry_ok}",
                      file=sys.stderr)
        check(all(p and n and r for _, p, n, r in fault_results) and
              len(fault_results) == len(fault_points),
              "r3_03_staged_fault_injection_rollback_retry",
              f"failures={[(p, pr, na, rr) for p, pr, na, rr in fault_results if not (pr and na and rr)]}")

        # 14. CORE-R4-01: backup deletion failure after the irreversible commit
        #     point must never roll back committed files or lose both old/new.
        r4b = tmp / "r4b"; r4b.mkdir()
        final_rels = [
            ("bridge", "bridge.shm"), ("ram", "ram.bin"), ("socket", "bridge.sock"),
            ("qemu_log", "logs/qemu.log"), ("sv_log", "logs/sv.log"),
            ("uart_log", "logs/uart.log"), ("manifest", "instance.json"),
        ]
        backup_cases = list(axi_instance.FINAL_ROLES) + ["all"]
        b_results = []
        for idx, fail_role in enumerate(backup_cases):
            case_root = r4b / f"bk{idx}"
            case_root.mkdir()
            name = f"bkcase{idx}"
            base = case_root / name
            base.mkdir(); (base / "logs").mkdir()
            old_data = {}
            for role, rel in final_rels:
                p = base / rel
                data = f"OLD_{role}_{idx}".encode()
                p.write_bytes(data)
                old_data[role] = data
            cfg = axi_instance.InstanceConfig.build(name, case_root, signature=f"BKSIG_{idx}")
            targets = (set(axi_instance.FINAL_ROLES) if fail_role == "all" else {fail_role})
            orig_unlink = os.unlink
            bpath_map = {cfg._backups[r]: r for r in targets}

            def inject_unlink(path, *a, **kw):
                try:
                    key = Path(path)
                except Exception:
                    key = None
                if key in bpath_map:
                    raise OSError(f"injected backup unlink failure {bpath_map[key]}")
                return orig_unlink(path, *a, **kw)

            with patch("os.unlink", side_effect=inject_unlink):
                cfg.initialize(signature=f"BKSIG_{idx}")
            assert cfg._initialized and cfg._commit_point_reached
            # Every final path must have the new installed resource (never missing).
            finals_ok = True
            for role, rel in final_rels:
                p = base / rel
                if not p.exists():
                    finals_ok = False
                elif role == "socket":
                    finals_ok = finals_ok and stat.S_ISSOCK(os.stat(p).st_mode)
                else:
                    finals_ok = finals_ok and p.read_bytes() != old_data[role]
            # Every failed backup must still contain its old original (or be
            # removed for successfully cleaned backups); residual is reported.
            residual = cfg.residual_backups()
            backup_ok = set(residual.keys()) == targets
            for role in targets:
                bp = cfg._backups[role]
                backup_ok = backup_ok and bp.exists() and bp.read_bytes() == old_data[role]
            for role in set(axi_instance.FINAL_ROLES) - targets:
                backup_ok = backup_ok and not cfg._backups[role].exists()
            # Retry cleanup with no fault removes finals + residual backups.
            cleaned = cfg.cleanup()
            cleanup_ok = (cleaned.get("status") == "CLEANED" and
                          not any((base / rel).exists() for _, rel in final_rels) and
                          not any(p.name.startswith(".a18-") for p in case_root.rglob("*")))
            # Fresh re-initialize after cleanup succeeds.
            retry_ok = False
            try:
                cfg2 = axi_instance.InstanceConfig.build(name, case_root)
                cfg2.initialize(signature=f"BKRETRY_{idx}")
                retry_ok = (b"BKRETRY_" in cfg2.bridge_path.read_bytes() and
                            cfg2.cleanup().get("status") == "CLEANED")
            except Exception as exc:
                errors.append(f"r4_01_retry_{fail_role}: {exc}")
            b_results.append((fail_role, finals_ok, backup_ok, cleanup_ok, retry_ok))
        check(all(all(x[1:]) for x in b_results) and len(b_results) == len(backup_cases),
              "r4_01_backup_delete_failure_preserves_committed",
              f"results={[x for x in b_results if not all(x[1:])]}")
        # Offline cleanup after backup-delete failure (simulated owner exit)
        # verifies preexisting backup identity and removes both finals + residual.
        case_root = r4b / "offline_residual"; case_root.mkdir()
        name = "offres"; base = case_root / name; base.mkdir(); (base / "logs").mkdir()
        old_bridge = b"OLD_OFF_BRIDGE"; old_ram = b"OLD_OFF_RAM"
        (base / "bridge.shm").write_bytes(old_bridge)
        (base / "ram.bin").write_bytes(old_ram)
        cfg_off = axi_instance.InstanceConfig.build(name, case_root)
        orig_unlink = os.unlink

        def fail_all_bak(path, *a, **kw):
            if str(path).endswith(".bak"):
                raise OSError("backup unlink offline residual")
            return orig_unlink(path, *a, **kw)

        with patch("os.unlink", side_effect=fail_all_bak):
            cfg_off.initialize(signature="OFFRES")
        # owner stops: close socket/release locks, leave manifest + files
        cfg_off._close_socket()
        cfg_off._release_locks()
        res_off = axi_instance.cleanup_from_manifest(cfg_off.manifest_path)
        check(res_off.get("status") == "CLEANED" and not base.exists() and
              not cfg_off.bridge_path.exists() and
              not any(p.name.startswith(".a18-") for p in case_root.rglob("*")),
              "r4_01_offline_cleanup_residual_backup",
              f"res={res_off}")

        # 15. CORE-R4-02: ownership/file identity checks for online/offline
        #     cleanup, manifest replace/re-read, and old-manifest replay.
        r4c = tmp / "r4c"; r4c.mkdir()
        # Online cleanup preserves replacement bridge and all other files.
        cfg_on = axi_instance.InstanceConfig.build("online", r4c).initialize(signature="ONLINE")
        snap_on = {r: sha_file(cfg_on._finals[r]) for r in axi_instance.FINAL_ROLES
                   if r not in ("socket", "bridge")}
        repl = r4c / "replacement_online"
        repl.write_bytes(b"REPLACED_ONLINE_BRIDGE")
        repl.replace(cfg_on.bridge_path)
        res_on = cfg_on.cleanup()
        online_ok = (res_on.get("status") == "CONFLICT" and
                     any(c.get("role") == "bridge" for c in res_on.get("conflicts", [])) and
                     cfg_on.bridge_path.read_bytes() == b"REPLACED_ONLINE_BRIDGE" and
                     cfg_on.manifest_path.exists() and
                     all(Path(cfg_on._finals[r]).exists() and
                         (r not in snap_on or sha_file(cfg_on._finals[r]) == snap_on[r])
                         for r in axi_instance.FINAL_ROLES))
        # Offline cleanup after simulated stop also preserves replaced bridge.
        res_on2 = axi_instance.cleanup_from_manifest(cfg_on.manifest_path)
        online_ok = online_ok and res_on2.get("status") == "CONFLICT" and \
            cfg_on.bridge_path.read_bytes() == b"REPLACED_ONLINE_BRIDGE" and \
            cfg_on.manifest_path.exists()
        check(online_ok, "r4_02_online_cleanup_preserves_replaced_file",
              f"res_on={res_on} res_off={res_on2}")
        # Retry basis: removing the foreign replacement allows cleanup to
        # complete removing remaining owned resources + manifest.
        cfg_on.bridge_path.unlink()
        res_retry = axi_instance.cleanup_from_manifest(cfg_on.manifest_path)
        check(res_retry.get("status") == "CLEANED" and
              not cfg_on.base_dir.exists(),
              "r4_02_cleanup_retry_after_replacement_removed",
              f"res={res_retry}")

        # Offline cleanup with replaced file + CLI conflict exit 3.
        cfg_off2 = axi_instance.InstanceConfig.build("offline", r4c).initialize(signature="OFFLINE")
        repl2 = r4c / "replacement_offline"
        repl2.write_bytes(b"REPLACED_OFFLINE_BRIDGE")
        repl2.replace(cfg_off2.bridge_path)
        cfg_off2._close_socket()
        cfg_off2._release_locks()
        res_off2 = axi_instance.cleanup_from_manifest(cfg_off2.manifest_path)
        cli_res = subprocess.run(
            [sys.executable, str(CLI), "cleanup", "--manifest", str(cfg_off2.manifest_path)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        check(res_off2.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge" for c in res_off2.get("conflicts", [])) and
              cfg_off2.bridge_path.read_bytes() == b"REPLACED_OFFLINE_BRIDGE" and
              cfg_off2.manifest_path.exists() and cli_res.returncode == 3 and
              "CONFLICT" in cli_res.stderr and
              cfg_off2.bridge_path.read_bytes() == b"REPLACED_OFFLINE_BRIDGE",
              "r4_02_offline_cleanup_preserves_replaced_file",
              f"res={res_off2} cli={cli_res.returncode}/{cli_res.stderr}")
        cfg_off2.bridge_path.unlink()
        cfg_off2_clean = axi_instance.cleanup_from_manifest(cfg_off2.manifest_path)
        check(cfg_off2_clean.get("status") == "CLEANED",
              "r4_02_offline_cleanup_retry", f"res={cfg_off2_clean}")

        # Online cleanup also refuses a replaced manifest file.
        cfg_mr = axi_instance.InstanceConfig.build("manifest_replace", r4c).initialize(signature="MR")
        snap_mr = {r: sha_file(cfg_mr._finals[r]) for r in axi_instance.FINAL_ROLES
                   if r != "socket"}
        badman = r4c / "bad_manifest"; badman.write_bytes(b'{"schema":1,"tampered":true}\n')
        badman.replace(cfg_mr.manifest_path)
        res_mr = cfg_mr.cleanup()
        check(res_mr.get("status") == "CONFLICT" and
              any(c.get("role") == "manifest" for c in res_mr.get("conflicts", [])) and
              cfg_mr.manifest_path.read_bytes() == b'{"schema":1,"tampered":true}\n' and
              all(Path(cfg_mr._finals[r]).exists() and
                  (r not in snap_mr or sha_file(cfg_mr._finals[r]) == snap_mr[r])
                  for r in axi_instance.FINAL_ROLES if r != "manifest"),
              "r4_02_replaced_manifest_preserved", f"res={res_mr}")

        # After-lock manifest re-read catches tampering between first read and
        # acquiring locks; resources are preserved and retry works after restore.
        cfg_rr = axi_instance.InstanceConfig.build("reread", r4c).initialize(signature="RR")
        original_manifest = cfg_rr.manifest_path.read_bytes()
        cfg_rr._close_socket(); cfg_rr._release_locks()
        orig_acquire = axi_instance.InstanceConfig._acquire_locks

        def acquire_then_tamper(self):
            orig_acquire(self)
            rec = json.loads(self.manifest_path.read_text())
            rec["session_id"] = "tampered-session"
            self.manifest_path.write_text(json.dumps(rec))

        res_rr = None
        with patch.object(axi_instance.InstanceConfig, "_acquire_locks", acquire_then_tamper):
            res_rr = axi_instance.cleanup_from_manifest(cfg_rr.manifest_path)
        check(res_rr.get("status") == "CONFLICT" and
              any(c.get("role") == "manifest" for c in res_rr.get("conflicts", [])) and
              all(p.exists() for p in (cfg_rr.bridge_path, cfg_rr.ram_path,
                                       cfg_rr.qemu_log, cfg_rr.sv_log,
                                       cfg_rr.uart_log, cfg_rr.manifest_path)),
              "r4_02_manifest_reread_after_lock", f"res={res_rr}")
        cfg_rr.manifest_path.write_bytes(original_manifest)
        res_rr_ok = axi_instance.cleanup_from_manifest(cfg_rr.manifest_path)
        check(res_rr_ok.get("status") == "CLEANED" and not cfg_rr.base_dir.exists(),
              "r4_02_manifest_reread_retry_cleanup", f"res={res_rr_ok}")

        # Old-manifest replay after a new instance reuses the same paths:
        # current files have new session/inodes -> conflict preserve all.
        old_cfg = axi_instance.InstanceConfig.build("replay", r4c).initialize(signature="REPLAY_OLD")
        old_manifest_bytes = old_cfg.manifest_path.read_bytes()
        old_cfg._close_socket(); old_cfg._release_locks()
        new_cfg = axi_instance.InstanceConfig.build("replay", r4c).initialize(signature="REPLAY_NEW")
        new_snap = {r: sha_file(new_cfg._finals[r]) for r in axi_instance.FINAL_ROLES
                    if r != "socket"}
        new_manifest_bytes = new_cfg.manifest_path.read_bytes()
        # simulate new instance stopped without cleanup (locks released, files left)
        new_cfg._close_socket(); new_cfg._release_locks()
        old_copy = r4c / "old_manifest_replay.json"
        old_copy.write_bytes(old_manifest_bytes)
        res_replay = axi_instance.cleanup_from_manifest(old_copy)
        replay_ok = (res_replay.get("status") == "CONFLICT" and
                     new_cfg.manifest_path.read_bytes() == new_manifest_bytes and
                     all(Path(new_cfg._finals[r]).exists() and
                         (r not in new_snap or sha_file(new_cfg._finals[r]) == new_snap[r])
                         for r in axi_instance.FINAL_ROLES))
        check(replay_ok, "r4_02_old_manifest_replay_preserves_new_files",
              f"res={res_replay}")
        res_new_clean = axi_instance.cleanup_from_manifest(new_cfg.manifest_path)
        check(res_new_clean.get("status") == "CLEANED" and not new_cfg.base_dir.exists(),
              "r4_02_old_manifest_replay_new_cleanup", f"res={res_new_clean}")

        # 16. CORE-R5-02: persistent session identity on managed files.
        #     Regular files carry user.hdvp_axi18_session xattr (survives
        #     normal writes/truncation, cleared on unlink+recreate even when
        #     the filesystem reuses the same inode); the Unix socket carries
        #     a locked hardlink ownership pin that anchors the inode.
        r5 = tmp / "r5"; r5.mkdir()

        def recreate_same_inode(path, data: bytes):
            old_ino = os.stat(path).st_ino
            path.unlink()
            path.write_bytes(data)
            new_ino = os.stat(path).st_ino
            return old_ino, new_ino

        # 16a. Normal writes to writable RAM/bridge/logs must not break
        #      ownership (online + offline cleanup still CLEANED).
        cfg_w = axi_instance.InstanceConfig.build("writable", r5).initialize(signature="WRITE")
        with open(cfg_w.bridge_path, "r+b") as f:
            f.seek(0); f.write(b"MUTATED_BRIDGE_RUNTIME"); f.truncate(4096)
        with open(cfg_w.ram_path, "r+b") as f:
            f.seek(0); f.write(b"RAM_RUNTIME_HEAD")
            f.seek(cfg_w.ram_size - 16); f.write(b"RAM_RUNTIME_TAIL")
        for lp in (cfg_w.qemu_log, cfg_w.sv_log, cfg_w.uart_log):
            with open(lp, "a") as f:
                f.write("runtime writable log line\n")
        res_w = cfg_w.cleanup()
        check(res_w.get("status") == "CLEANED" and not cfg_w.base_dir.exists() and
              not any(p.name.startswith(".a18-") for p in r5.rglob("*")),
              "r5_02_normal_writes_cleanup", f"res={res_w}")

        cfg_wo = axi_instance.InstanceConfig.build("writable_off", r5).initialize(signature="WRITE_OFF")
        cfg_wo._close_socket(); cfg_wo._release_locks()
        with open(cfg_wo.ram_path, "r+b") as f:
            f.seek(64); f.write(b"OFFLINE_RUNTIME_RAM_WRITE")
        with open(cfg_wo.bridge_path, "r+b") as f:
            f.seek(16); f.write(b"OFFLINE_RUNTIME_BRIDGE_WRITE")
        with open(cfg_wo.uart_log, "a") as f:
            f.write("offline runtime log line\n")
        res_wo = axi_instance.cleanup_from_manifest(cfg_wo.manifest_path)
        check(res_wo.get("status") == "CLEANED" and not cfg_wo.base_dir.exists(),
              "r5_02_offline_normal_writes_cleanup", f"res={res_wo}")

        # 16b. Bridge unlink+recreate with same inode (reviewer probe):
        #      online cleanup must CONFLICT and preserve replacement + others;
        #      remove replacement then offline cleanup succeeds.
        cfg_b = axi_instance.InstanceConfig.build("reuse_on", r5).initialize(signature="REUSE_ON")
        snap_b = {r: sha_file(cfg_b._finals[r]) for r in axi_instance.FINAL_ROLES
                  if r not in ("bridge", "socket")}
        pin_id_b = os.lstat(cfg_b._socket_pin).st_ino
        old_ino, new_ino = recreate_same_inode(cfg_b.bridge_path, b"UNRELATED_ONLINE_BRIDGE")
        res_b = cfg_b.cleanup()
        check(res_b.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge" and c.get("reason") == "session_marker_missing"
                  for c in res_b.get("conflicts", [])) and
              old_ino == new_ino and
              cfg_b.bridge_path.read_bytes() == b"UNRELATED_ONLINE_BRIDGE" and
              cfg_b.manifest_path.exists() and
              os.lstat(cfg_b._socket_pin).st_ino == pin_id_b and
              all(Path(cfg_b._finals[r]).exists() and sha_file(cfg_b._finals[r]) == h
                  for r, h in snap_b.items()),
              "r5_02_online_bridge_recreate_same_inode_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_b}")
        cfg_b.bridge_path.unlink()
        res_b_retry = axi_instance.cleanup_from_manifest(cfg_b.manifest_path)
        check(res_b_retry.get("status") == "CLEANED" and not cfg_b.base_dir.exists() and
              not any(p.name.startswith(".a18-") for p in r5.rglob("*")),
              "r5_02_online_reuse_retry_cleanup", f"res={res_b_retry}")

        cfg_bo = axi_instance.InstanceConfig.build("reuse_off", r5).initialize(signature="REUSE_OFF")
        cfg_bo._close_socket(); cfg_bo._release_locks()
        snap_bo = {r: sha_file(cfg_bo._finals[r]) for r in axi_instance.FINAL_ROLES
                   if r not in ("bridge", "socket")}
        old_ino, new_ino = recreate_same_inode(cfg_bo.bridge_path, b"UNRELATED_OFFLINE_BRIDGE")
        res_bo = axi_instance.cleanup_from_manifest(cfg_bo.manifest_path)
        cli_bo = subprocess.run(
            [sys.executable, str(CLI), "cleanup", "--manifest", str(cfg_bo.manifest_path)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        check(res_bo.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge" and c.get("reason") == "session_marker_missing"
                  for c in res_bo.get("conflicts", [])) and
              old_ino == new_ino and
              cfg_bo.bridge_path.read_bytes() == b"UNRELATED_OFFLINE_BRIDGE" and
              cfg_bo.manifest_path.exists() and
              all(Path(cfg_bo._finals[r]).exists() and sha_file(cfg_bo._finals[r]) == h
                  for r, h in snap_bo.items()) and
              cli_bo.returncode == 3 and "CONFLICT" in cli_bo.stderr,
              "r5_02_offline_bridge_recreate_same_inode_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_bo} cli={cli_bo.returncode}")
        cfg_bo.bridge_path.unlink()
        res_bo_retry = axi_instance.cleanup_from_manifest(cfg_bo.manifest_path)
        check(res_bo_retry.get("status") == "CLEANED" and not cfg_bo.base_dir.exists(),
              "r5_02_offline_reuse_retry_cleanup", f"res={res_bo_retry}")

        # 16c. Writable RAM unlink+recreate same inode: xattr identity (not
        #      mtime/hash) must detect both online and offline.
        cfg_ram = axi_instance.InstanceConfig.build("ram_on", r5).initialize(signature="RAM_ON")
        snap_ram = {r: sha_file(cfg_ram._finals[r]) for r in axi_instance.FINAL_ROLES
                    if r not in ("ram", "socket")}
        old_ino, new_ino = recreate_same_inode(cfg_ram.ram_path, b"UNRELATED_RAM_CONTENT")
        res_ram = cfg_ram.cleanup()
        check(res_ram.get("status") == "CONFLICT" and
              any(c.get("role") == "ram" and c.get("reason") == "session_marker_missing"
                  for c in res_ram.get("conflicts", [])) and
              old_ino == new_ino and
              cfg_ram.ram_path.read_bytes() == b"UNRELATED_RAM_CONTENT" and
              cfg_ram.manifest_path.exists() and
              all(Path(cfg_ram._finals[r]).exists() and sha_file(cfg_ram._finals[r]) == h
                  for r, h in snap_ram.items()),
              "r5_02_online_ram_recreate_same_inode_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_ram}")
        cfg_ram.ram_path.unlink()
        res_ram_retry = axi_instance.cleanup_from_manifest(cfg_ram.manifest_path)
        check(res_ram_retry.get("status") == "CLEANED" and not cfg_ram.base_dir.exists(),
              "r5_02_online_ram_reuse_retry_cleanup", f"res={res_ram_retry}")

        cfg_ramo = axi_instance.InstanceConfig.build("ram_off", r5).initialize(signature="RAM_OFF")
        cfg_ramo._close_socket(); cfg_ramo._release_locks()
        snap_ramo = {r: sha_file(cfg_ramo._finals[r]) for r in axi_instance.FINAL_ROLES
                     if r not in ("ram", "socket")}
        old_ino, new_ino = recreate_same_inode(cfg_ramo.ram_path, b"UNRELATED_OFFLINE_RAM")
        res_ramo = axi_instance.cleanup_from_manifest(cfg_ramo.manifest_path)
        check(res_ramo.get("status") == "CONFLICT" and
              any(c.get("role") == "ram" and c.get("reason") == "session_marker_missing"
                  for c in res_ramo.get("conflicts", [])) and
              old_ino == new_ino and
              cfg_ramo.ram_path.read_bytes() == b"UNRELATED_OFFLINE_RAM" and
              cfg_ramo.manifest_path.exists() and
              all(Path(cfg_ramo._finals[r]).exists() and sha_file(cfg_ramo._finals[r]) == h
                  for r, h in snap_ramo.items()),
              "r5_02_offline_ram_recreate_same_inode_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_ramo}")
        cfg_ramo.ram_path.unlink()
        res_ramo_retry = axi_instance.cleanup_from_manifest(cfg_ramo.manifest_path)
        check(res_ramo_retry.get("status") == "CLEANED" and not cfg_ramo.base_dir.exists(),
              "r5_02_offline_ram_reuse_retry_cleanup", f"res={res_ramo_retry}")

        # 16d. Log file unlink+recreate same inode.
        cfg_log = axi_instance.InstanceConfig.build("log_on", r5).initialize(signature="LOG_ON")
        old_ino, new_ino = recreate_same_inode(cfg_log.sv_log, b"UNRELATED_SV_LOG")
        res_log = cfg_log.cleanup()
        check(res_log.get("status") == "CONFLICT" and
              any(c.get("role") == "sv_log" and c.get("reason") == "session_marker_missing"
                  for c in res_log.get("conflicts", [])) and
              old_ino == new_ino and cfg_log.sv_log.read_bytes() == b"UNRELATED_SV_LOG" and
              cfg_log.manifest_path.exists(),
              "r5_02_log_recreate_conflict", f"old_ino={old_ino} new_ino={new_ino} res={res_log}")
        cfg_log.sv_log.unlink()
        res_log_retry = axi_instance.cleanup_from_manifest(cfg_log.manifest_path)
        check(res_log_retry.get("status") == "CLEANED" and not cfg_log.base_dir.exists(),
              "r5_02_log_recreate_retry_cleanup", f"res={res_log_retry}")

        # 16e. Manifest unlink+recreate with identical valid content (same
        #      inode) loses xattr; cleanup must conflict and preserve content.
        cfg_man = axi_instance.InstanceConfig.build("man_on", r5).initialize(signature="MAN_ON")
        cfg_man._close_socket(); cfg_man._release_locks()
        old_manifest_bytes = cfg_man.manifest_path.read_bytes()
        old_ino, new_ino = recreate_same_inode(cfg_man.manifest_path, old_manifest_bytes)
        res_man = axi_instance.cleanup_from_manifest(cfg_man.manifest_path)
        check(res_man.get("status") == "CONFLICT" and
              any(c.get("role") == "manifest" and c.get("reason") == "session_marker_missing"
                  for c in res_man.get("conflicts", [])) and
              old_ino == new_ino and
              cfg_man.manifest_path.read_bytes() == old_manifest_bytes and
              cfg_man.bridge_path.exists() and cfg_man.ram_path.exists(),
              "r5_02_manifest_recreate_conflict",
              f"old_ino={old_ino} new_ino={new_ino} res={res_man}")
        os.setxattr(cfg_man.manifest_path, axi_instance.SESSION_XATTR,
                    f"hdvp-axi18-v1:{cfg_man.session_id}:manifest".encode())
        res_man_retry = axi_instance.cleanup_from_manifest(cfg_man.manifest_path)
        check(res_man_retry.get("status") == "CLEANED" and not cfg_man.base_dir.exists(),
              "r5_02_manifest_recreate_retry_cleanup", f"res={res_man_retry}")

        # 16f. Socket ownership pin anchors the inode: unlink+recreate yields
        #      a different inode even offline, and cleanup preserves replacement.
        cfg_sock = axi_instance.InstanceConfig.build("sock_on", r5).initialize(signature="SOCK_ON")
        old_sock_ino = os.stat(cfg_sock.socket_path).st_ino
        pin_ino = os.lstat(cfg_sock._socket_pin).st_ino
        snap_sock = {r: sha_file(cfg_sock._finals[r]) for r in axi_instance.FINAL_ROLES
                     if r not in ("socket",)}
        cfg_sock.socket_path.unlink()
        new_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        new_srv.bind(str(cfg_sock.socket_path))
        new_srv.listen(1)
        new_srv.close()
        new_sock_ino = os.stat(cfg_sock.socket_path).st_ino
        res_sock = cfg_sock.cleanup()
        check(res_sock.get("status") == "CONFLICT" and
              any(c.get("role") == "socket" and c.get("reason") == "identity_changed"
                  for c in res_sock.get("conflicts", [])) and
              old_sock_ino == pin_ino and new_sock_ino != old_sock_ino and
              stat.S_ISSOCK(os.stat(cfg_sock.socket_path).st_mode) and
              os.lstat(cfg_sock._socket_pin).st_ino == old_sock_ino and
              cfg_sock.manifest_path.exists() and
              all(Path(cfg_sock._finals[r]).exists() and sha_file(cfg_sock._finals[r]) == h
                  for r, h in snap_sock.items()),
              "r5_02_socket_pin_recreate_conflict",
              f"old={old_sock_ino} new={new_sock_ino} pin={pin_ino} res={res_sock}")
        cfg_sock.socket_path.unlink()
        res_sock_retry = axi_instance.cleanup_from_manifest(cfg_sock.manifest_path)
        check(res_sock_retry.get("status") == "CLEANED" and not cfg_sock.base_dir.exists() and
              not any(p.name.startswith(".a18-") for p in r5.rglob("*")),
              "r5_02_socket_pin_reuse_retry_cleanup", f"res={res_sock_retry}")

        # 16g. Pre-existing unrelated socket pin path is protected preflight.
        cfg_pin = axi_instance.InstanceConfig.build("pin_pre", r5)
        cfg_pin.base_dir.mkdir(parents=True, exist_ok=True)
        cfg_pin._socket_pin.write_bytes(b"PIN_SENTINEL_KEEP")
        pin_rejected = False
        try:
            cfg_pin.initialize(signature="PIN_PRE")
        except axi_instance.InstanceError:
            pin_rejected = True
        pin_sentinel_ok = (pin_rejected and
                           cfg_pin._socket_pin.read_bytes() == b"PIN_SENTINEL_KEEP" and
                           not cfg_pin.bridge_path.exists() and
                           not cfg_pin.manifest_path.exists())
        cfg_pin._socket_pin.unlink()
        cfg_pin.initialize(signature="PIN_PRE_RETRY")
        pin_retry_ok = (cfg_pin.cleanup().get("status") == "CLEANED" and
                        not cfg_pin.base_dir.exists())
        check(pin_sentinel_ok and pin_retry_ok, "r5_02_pre_existing_owner_pin_protected",
              f"rejected={pin_rejected} sentinel={pin_sentinel_ok} retry={pin_retry_ok}")

        # 16h. Missing session xattr fails closed (CONFLICT + preserve all)
        #      and cleanup can proceed after operator removes the unverifiable file.
        cfg_x = axi_instance.InstanceConfig.build("xattr_missing", r5).initialize(signature="XATTR")
        os.removexattr(cfg_x.ram_path, axi_instance.SESSION_XATTR)
        res_x = cfg_x.cleanup()
        x_ok = (res_x.get("status") == "CONFLICT" and
                any(c.get("role") == "ram" and c.get("reason") == "session_marker_missing"
                    for c in res_x.get("conflicts", [])) and
                all(Path(cfg_x._finals[r]).exists() for r in axi_instance.FINAL_ROLES) and
                cfg_x.manifest_path.exists())
        cfg_x.ram_path.unlink()
        res_x_retry = axi_instance.cleanup_from_manifest(cfg_x.manifest_path)
        check(x_ok and res_x_retry.get("status") == "CLEANED" and
              not cfg_x.base_dir.exists(),
              "r5_02_missing_xattr_fail_closed", f"res={res_x} retry={res_x_retry}")

        # 17. CORE-R6R7-01: residual backup ownership pin.  A backup path
        #     recreated after successful commit must never be claimed; a real
        #     residual backup is removable only while its session-created
        #     hardlink pin proves ownership (pre-existing xattrs untouched).
        r67 = tmp / "r67"; r67.mkdir()

        def make_with_preimage(name, sig, xattr=None):
            cfg = axi_instance.InstanceConfig.build(name, r67)
            cfg.base_dir.mkdir(parents=True, exist_ok=True)
            cfg.bridge_path.write_bytes(b"PREIMAGE_BRIDGE_" + name.encode())
            if xattr is not None:
                os.setxattr(cfg.bridge_path, "user.hdvsoc_preimage_test", xattr)
            old_ino = cfg.bridge_path.stat().st_ino
            cfg.initialize(signature=sig, bridge_size=4096)
            return cfg, old_ino

        def make_residual(name, sig, xattr=None):
            cfg = axi_instance.InstanceConfig.build(name, r67)
            cfg.base_dir.mkdir(parents=True, exist_ok=True)
            data = b"PREIMAGE_RESIDUAL_" + name.encode()
            cfg.bridge_path.write_bytes(data)
            if xattr is not None:
                os.setxattr(cfg.bridge_path, "user.hdvsoc_preimage_test", xattr)
            old_ino = cfg.bridge_path.stat().st_ino
            backup = cfg._backups["bridge"]
            bpin = cfg._backup_pins["bridge"]
            orig_unlink = os.unlink

            def fail_bak(path, *a, **kw):
                if os.path.abspath(str(path)) == os.path.abspath(str(backup)):
                    raise OSError("injected residual backup unlink failure")
                return orig_unlink(path, *a, **kw)

            with patch("os.unlink", side_effect=fail_bak):
                cfg.initialize(signature=sig, bridge_size=4096)
            assert backup.exists() and bpin.exists(), "residual backup/pin not left"
            return cfg, old_ino, backup, bpin, data

        # 17a. Normal commit removed .bak; unrelated file recreated at the
        #      same .bak path (same inode reuse) must conflict+preserve online.
        cfg_nr, old_ino = make_with_preimage("bak_recreate_on", "BAK_ON")
        bpath = cfg_nr._backups["bridge"]
        bpin = cfg_nr._backup_pins["bridge"]
        nr_pre = (not bpath.exists() and not bpin.exists())
        bpath.write_bytes(b"UNRELATED_BACKUP_ONLINE")
        new_ino = bpath.stat().st_ino
        snap_nr = {r: sha_file(cfg_nr._finals[r]) for r in axi_instance.FINAL_ROLES
                   if r not in ("socket", "bridge")}
        res_nr = cfg_nr.cleanup()
        check(nr_pre and res_nr.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge_backup" and
                  c.get("reason") == "backup_ownership_pin_missing"
                  for c in res_nr.get("conflicts", [])) and
              old_ino == new_ino and
              bpath.read_bytes() == b"UNRELATED_BACKUP_ONLINE" and
              not bpin.exists() and cfg_nr.manifest_path.exists() and
              all(Path(cfg_nr._finals[r]).exists() and sha_file(cfg_nr._finals[r]) == h
                  for r, h in snap_nr.items()),
              "r6r7_01_normal_commit_backup_recreate_online_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_nr}")
        bpath.unlink()
        res_nr_retry = axi_instance.cleanup_from_manifest(cfg_nr.manifest_path)
        check(res_nr_retry.get("status") == "CLEANED" and
              not cfg_nr.base_dir.exists(),
              "r6r7_01_normal_commit_backup_recreate_online_retry",
              f"res={res_nr_retry}")

        # 17b. Same normal-commit recreation scenario with offline cleanup.
        cfg_no, old_ino = make_with_preimage("bak_recreate_off", "BAK_OFF")
        cfg_no._close_socket(); cfg_no._release_locks()
        bpath_o = cfg_no._backups["bridge"]
        bpath_o.write_bytes(b"UNRELATED_BACKUP_OFFLINE")
        new_ino = bpath_o.stat().st_ino
        res_no = axi_instance.cleanup_from_manifest(cfg_no.manifest_path)
        cli_no = subprocess.run(
            [sys.executable, str(CLI), "cleanup", "--manifest", str(cfg_no.manifest_path)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        check(res_no.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge_backup" and
                  c.get("reason") == "backup_ownership_pin_missing"
                  for c in res_no.get("conflicts", [])) and
              old_ino == new_ino and
              bpath_o.read_bytes() == b"UNRELATED_BACKUP_OFFLINE" and
              cli_no.returncode == 3 and "CONFLICT" in cli_no.stderr and
              cfg_no.manifest_path.exists(),
              "r6r7_01_normal_commit_backup_recreate_offline_preserved",
              f"old_ino={old_ino} new_ino={new_ino} res={res_no} cli={cli_no.returncode}")
        bpath_o.unlink()
        res_no_retry = axi_instance.cleanup_from_manifest(cfg_no.manifest_path)
        check(res_no_retry.get("status") == "CLEANED" and
              not cfg_no.base_dir.exists(),
              "r6r7_01_normal_commit_backup_recreate_offline_retry",
              f"res={res_no_retry}")

        # 17c. Real residual backup unchanged: online + offline cleanup both
        #      succeed and remove backup+pin; pre-existing user xattr untouched.
        cfg_ru, old_ino, backup_u, bpin_u, data_u = make_residual(
            "res_unchanged_on", "RES_ON", xattr=b"KEEP_ATTR_ON")
        xattr_ok_u = (os.getxattr(backup_u, "user.hdvsoc_preimage_test") == b"KEEP_ATTR_ON" and
                      backup_u.read_bytes() == data_u and
                      os.lstat(backup_u).st_ino == old_ino == os.lstat(bpin_u).st_ino)
        res_ru = cfg_ru.cleanup()
        check(xattr_ok_u and res_ru.get("status") == "CLEANED" and
              not cfg_ru.base_dir.exists() and
              not any(p.name.startswith(".a18-") for p in (r67 / "res_unchanged_on").rglob("*")),
              "r6r7_01_residual_backup_unchanged_online_cleanup",
              f"xattr={xattr_ok_u} res={res_ru}")

        cfg_ro, old_ino, backup_o, bpin_o, data_o = make_residual(
            "res_unchanged_off", "RES_OFF", xattr=b"KEEP_ATTR_OFF")
        cfg_ro._close_socket(); cfg_ro._release_locks()
        xattr_ok_o = (os.getxattr(backup_o, "user.hdvsoc_preimage_test") == b"KEEP_ATTR_OFF" and
                      backup_o.read_bytes() == data_o)
        res_ro = axi_instance.cleanup_from_manifest(cfg_ro.manifest_path)
        check(xattr_ok_o and res_ro.get("status") == "CLEANED" and
              not cfg_ro.base_dir.exists(),
              "r6r7_01_residual_backup_unchanged_offline_cleanup",
              f"xattr={xattr_ok_o} res={res_ro}")

        # 17d. Real residual backup replaced at .bak path: pin anchors old
        #      inode -> new file gets different inode, CONFLICT preserves it;
        #      removing replacement lets retry cleanup remove residual pin.
        cfg_ro2, old_ino, backup_r, bpin_r, _ = make_residual(
            "res_replaced_on", "REP_ON")
        old_pin_ino = os.lstat(bpin_r).st_ino
        backup_r.unlink(); backup_r.write_bytes(b"UNRELATED_RESIDUAL_ONLINE")
        new_ino = backup_r.stat().st_ino
        res_rr = cfg_ro2.cleanup()
        check(res_rr.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge_backup" and
                  c.get("reason") == "backup_identity_changed"
                  for c in res_rr.get("conflicts", [])) and
              new_ino != old_ino and
              backup_r.read_bytes() == b"UNRELATED_RESIDUAL_ONLINE" and
              os.lstat(bpin_r).st_ino == old_pin_ino == old_ino and
              cfg_ro2.manifest_path.exists(),
              "r6r7_01_residual_backup_replaced_online_preserved",
              f"old={old_ino} new={new_ino} res={res_rr}")
        backup_r.unlink()
        res_rr_retry = axi_instance.cleanup_from_manifest(cfg_ro2.manifest_path)
        check(res_rr_retry.get("status") == "CLEANED" and
              not cfg_ro2.base_dir.exists(),
              "r6r7_01_residual_backup_replaced_online_retry",
              f"res={res_rr_retry}")

        cfg_ro3, old_ino, backup_r2, bpin_r2, _ = make_residual(
            "res_replaced_off", "REP_OFF")
        cfg_ro3._close_socket(); cfg_ro3._release_locks()
        backup_r2.unlink(); backup_r2.write_bytes(b"UNRELATED_RESIDUAL_OFFLINE")
        new_ino = backup_r2.stat().st_ino
        res_rr2 = axi_instance.cleanup_from_manifest(cfg_ro3.manifest_path)
        check(res_rr2.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge_backup" and
                  c.get("reason") == "backup_identity_changed"
                  for c in res_rr2.get("conflicts", [])) and
              new_ino != old_ino and
              backup_r2.read_bytes() == b"UNRELATED_RESIDUAL_OFFLINE" and
              os.lstat(bpin_r2).st_ino == old_ino and
              cfg_ro3.manifest_path.exists(),
              "r6r7_01_residual_backup_replaced_offline_preserved",
              f"old={old_ino} new={new_ino} res={res_rr2}")
        backup_r2.unlink()
        res_rr2_retry = axi_instance.cleanup_from_manifest(cfg_ro3.manifest_path)
        check(res_rr2_retry.get("status") == "CLEANED" and
              not cfg_ro3.base_dir.exists(),
              "r6r7_01_residual_backup_replaced_offline_retry",
              f"res={res_rr2_retry}")

        # 17e. Residual backup kept but pin removed -> conflict+preserve;
        #      restoring the pin allows cleanup to proceed.
        cfg_pm, old_ino, backup_pm, bpin_pm, data_pm = make_residual(
            "res_pin_missing", "PIN_MISS")
        bpin_pm.unlink()
        res_pm = cfg_pm.cleanup()
        check(res_pm.get("status") == "CONFLICT" and
              any(c.get("role") == "bridge_backup" and
                  c.get("reason") == "backup_ownership_pin_missing"
                  for c in res_pm.get("conflicts", [])) and
              backup_pm.read_bytes() == data_pm and
              cfg_pm.manifest_path.exists(),
              "r6r7_01_residual_backup_pin_missing_conflict",
              f"res={res_pm}")
        os.link(backup_pm, bpin_pm)
        res_pm_retry = axi_instance.cleanup_from_manifest(cfg_pm.manifest_path)
        check(res_pm_retry.get("status") == "CLEANED" and
              not cfg_pm.base_dir.exists(),
              "r6r7_01_residual_backup_pin_restored_cleanup",
              f"res={res_pm_retry}")

        # 17f. Rollback must restore pre-existing file and its user xattrs
        #      without our backup pin or any .a18-* residue.
        cfg_rb = axi_instance.InstanceConfig.build("xattr_rollback", r67)
        cfg_rb.base_dir.mkdir(parents=True, exist_ok=True)
        pre_data = b"PREIMAGE_XATTR_ROLLBACK"
        cfg_rb.bridge_path.write_bytes(pre_data)
        os.setxattr(cfg_rb.bridge_path, "user.hdvsoc_preimage_test", b"KEEP_RB")

        def fail_install_bridge(point):
            if point == "install_bridge":
                raise RuntimeError("injected rollback fault after backup pin")

        cfg_rb._fault_hook = fail_install_bridge
        rb_raised = False
        try:
            cfg_rb.initialize(signature="XATTR_RB")
        except RuntimeError:
            rb_raised = True
        cfg_rb._fault_hook = None
        rb_xattr = b""
        try:
            rb_xattr = os.getxattr(cfg_rb.bridge_path, "user.hdvsoc_preimage_test")
        except OSError:
            pass
        rb_ok = (rb_raised and cfg_rb.bridge_path.read_bytes() == pre_data and
                 rb_xattr == b"KEEP_RB" and
                 not cfg_rb._backups["bridge"].exists() and
                 not cfg_rb._backup_pins["bridge"].exists() and
                 not any(p.name.startswith(".a18-") for p in cfg_rb.base_dir.rglob("*")))
        cfg_rb.initialize(signature="XATTR_RB_RETRY")
        rb_retry = cfg_rb.cleanup()
        check(rb_ok and rb_retry.get("status") == "CLEANED" and
              not cfg_rb.base_dir.exists(),
              "r6r7_01_rollback_preserves_preimage_xattrs",
              f"raised={rb_raised} bytes={cfg_rb.bridge_path.read_bytes() if cfg_rb.bridge_path.exists() else None} xattr={rb_xattr} retry={rb_retry}")

        # 10. H01 launch script inventory: active AXI/QEMU launchers must use
        #     instance-unique paths/supervisor and no global kill commands.
        scripts = [
            "examples/bidirectional_axi/linux/run_linux_axi11_test.sh",
            "examples/bidirectional_axi/run_axi_dma_example_verilator.sh",
            "sim/run_axi_soc_verilator.sh",
            "sim/run_axi_bidir_verilator.sh",
            "sim/run_axi_backend_verilator.sh",
            "sim/run_axi_soc_mmio_verilator.sh",
            "sim/run_reverse_async_qemu.sh",
            "sim/run_axi_core_verilator.sh",
            "sim/run_axi_soc_mmio_verilator.sh",
            "linux-driver/run_linux_dma_test.sh",
        ]
        bad_scripts = []
        for rel in sorted(set(scripts)):
            p = REPO / rel
            text = p.read_text()
            if "pkill" in text or "killall" in text:
                bad_scripts.append((rel, "global kill"))
            if ("mktemp" not in text) and ("sim_supervisor.py" not in text):
                bad_scripts.append((rel, "no unique temp/supervisor"))
        check(not bad_scripts, "launch_script_isolation_inventory",
              f"issues={bad_scripts}")
    except Exception as exc:
        import traceback
        traceback.print_exc()
        errors.append(f"exception: {exc}")
    finally:
        for p in procs:
            try:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=2)
            except Exception:
                pass
        shutil.rmtree(tmp, ignore_errors=True)

    print(f"AXI18_INSTANCE_TEST: {'PASS' if not errors else 'FAIL'} checks={len(checks)} errors={len(errors)}")
    if errors:
        for e in errors:
            print("ERROR: " + e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""AXI-18 / H01 instance isolation: generated QEMU/SV paths + exclusive locks.

CORE-R3 fixes:
- CORE-R3-01: all path/name/inode locks live in one global per-user lock
  namespace (not under the instance root), so instances declared under
  different roots still conflict on shared resources.
- CORE-R3-02: the complete resource inventory (bridge, RAM, socket, each log,
  manifest, manifest temp/stage paths, backup paths, base/log dirs and
  existing inode aliases) is validated and locked before any write.
- CORE-R3-03: initialize() stages every new file/socket in locked temporary
  paths, backs up pre-existing final files before atomic replace, and on any
  failure restores only the pre-existing files it touched and removes only
  resources/staging paths/directories created by this attempt; locks are
  always released so retries work.
"""
from __future__ import annotations

import argparse
import errno
import fcntl
import hashlib
import json
import os
import re
import socket
import stat as statmod
import sys
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
import hdvsoc_platform  # noqa: E402

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
BRIDGE_MAGIC = b"HDVP-AXI18-BRIDGE\n"
# Unified per-user lock namespace shared by every instance root.  Do not
# derive this from InstanceConfig.root or an instance-specific environment
# variable: two instances with different roots must still lock the same global
# path/inode keys for shared resources.
GLOBAL_LOCK_ROOT = (Path(tempfile.gettempdir()) / f"hdvp-axi18-locks-{os.getuid()}").resolve(strict=False)
FINAL_ROLES = ("bridge", "ram", "socket", "qemu_log", "sv_log", "uart_log", "manifest")
DIR_ROLES = ("base_dir", "log_dir")
SESSION_XATTR = "user.hdvp_axi18_session"


class InstanceError(Exception):
    pass


class InstanceConflict(InstanceError):
    pass


def _norm_path(value, root: Path) -> Path:
    p = Path(value).expanduser()
    if not p.is_absolute():
        p = root / p
    return p.resolve(strict=False)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _path_lock_key(path: Path) -> str:
    return "path-" + hashlib.sha256(str(path.resolve(strict=False)).encode()).hexdigest()


def _aux_paths(final: Path):
    h = hashlib.sha256(str(final).encode()).hexdigest()[:12]
    return final.parent / f".a18-{h}.tmp", final.parent / f".a18-{h}.bak"


def _pin_path(final: Path) -> Path:
    # Socket files cannot carry user xattrs on Linux; keep a locked hardlink
    # ownership pin to the installed socket inode so the inode cannot be
    # reused by an unlink+recreate replacement and its presence is verifiable.
    h = hashlib.sha256(str(final).encode()).hexdigest()[:12]
    return final.parent / f".a18-{h}.pin"


def _backup_pin_path(final: Path) -> Path:
    # CORE-R6R7-01: a residual backup must carry an ownership pin hardlink
    # created by this session.  The pin does NOT alter the pre-existing
    # user file's content or user xattrs; it anchors the backup inode so a
    # later unlink+recreate at the same .bak path cannot be mistaken for it.
    h = hashlib.sha256(str(final).encode()).hexdigest()[:12]
    return final.parent / f".a18-{h}.bak.pin"


def _inode_key(st):
    return f"inode-{st.st_dev}-{st.st_ino}"


class InstanceConfig:
    schema = 1

    def __init__(self, data: dict):
        name = data.get("name")
        if not isinstance(name, str) or not NAME_RE.match(name):
            raise InstanceError(f"invalid instance name: {name!r} (allowed [A-Za-z0-9][A-Za-z0-9_.-]{{0,63}})")
        self.name = name
        self.root = Path(data["root"]).resolve(strict=False)
        self.dev_id = int(data.get("dev_id", 0))
        self.bridge_path = Path(data["bridge_path"]).resolve(strict=False)
        self.ram_path = Path(data["ram_path"]).resolve(strict=False)
        self.socket_path = Path(data["socket_path"]).resolve(strict=False)
        self.log_dir = Path(data["log_dir"]).resolve(strict=False)
        self.qemu_log = Path(data.get("qemu_log", self.log_dir / "qemu.log")).resolve(strict=False)
        self.sv_log = Path(data.get("sv_log", self.log_dir / "sv.log")).resolve(strict=False)
        self.uart_log = Path(data.get("uart_log", self.log_dir / "uart.log")).resolve(strict=False)
        self.manifest_path = Path(data.get("manifest_path", self.root / self.name / "instance.json")).resolve(strict=False)
        self.base_dir = self.manifest_path.parent
        self.manifest_stage_path, self.manifest_backup_path = _aux_paths(self.manifest_path)
        self.socket_pin_path = _pin_path(self.socket_path)
        self._socket_pin = self.socket_pin_path
        self.ram_base = int(data["ram_base"])
        self.ram_size = int(data["ram_size"])
        self.proxy_base = int(data["proxy_base"])
        self.proxy_size = int(data["proxy_size"])
        self.address_map_path = Path(data.get("address_map_path", str(hdvsoc_platform.MAP_PATH))).resolve(strict=False)
        self.address_map_sha256 = data["address_map_sha256"]
        self.default_bridge_size = int(data.get("default_bridge_size", 4096))
        self.socket_path_limit = int(data.get("socket_path_limit", 100))
        # CORE-R3-01: one global per-user lock namespace for every root.
        self.lock_dir = GLOBAL_LOCK_ROOT
        self.signature = data.get("signature", "")
        self.session_id = data.get("session_id", "")
        self.installed_identity = dict(data.get("installed_identity", {}))
        self.preexisting_identity = dict(data.get("preexisting_identity", {}))
        self._residual_backups = {}
        self._commit_point_reached = False
        self._preexisting_socket_pin = False
        self._socket_pin_created = False
        self._fault_hook = None
        self._lock_fds = []
        self._lock_labels = []
        self._lock_keys = set()
        self._socket = None
        self._initialized = False
        self._finals = {
            "bridge": self.bridge_path,
            "ram": self.ram_path,
            "socket": self.socket_path,
            "qemu_log": self.qemu_log,
            "sv_log": self.sv_log,
            "uart_log": self.uart_log,
            "manifest": self.manifest_path,
        }
        self._stages = {role: _aux_paths(p)[0] for role, p in self._finals.items()}
        self._backups = {role: _aux_paths(p)[1] for role, p in self._finals.items()}
        self._backup_pins = {role: _backup_pin_path(p) for role, p in self._finals.items()}
        self._backup_pins_created = set()
        self._dirs = {"base_dir": self.base_dir, "log_dir": self.log_dir}
        self._validate_resources()

    # ---------------- validation / path inventory (CORE-R3-02) ----------------
    def all_resource_paths(self) -> dict:
        out = {}
        for role in FINAL_ROLES:
            out[f"final:{role}"] = self._finals[role]
            out[f"stage:{role}"] = self._stages[role]
            out[f"backup:{role}"] = self._backups[role]
        for role in DIR_ROLES:
            out[f"dir:{role}"] = self._dirs[role]
        out["pin:socket"] = self._socket_pin
        for role in FINAL_ROLES:
            out[f"pin:backup:{role}"] = self._backup_pins[role]
        return out

    def aux_paths(self) -> dict:
        return {role: {"stage": self._stages[role], "backup": self._backups[role]}
                for role in FINAL_ROLES}

    def resource_paths(self) -> dict:
        return self.all_resource_paths()

    def _is_within(self, child: Path, parent: Path) -> bool:
        try:
            child.relative_to(parent)
            return True
        except ValueError:
            return False

    def _validate_resources(self):
        allp = self.all_resource_paths()
        # Canonical path equality/aliases (symlinks/.. already resolved).
        seen = {}
        for role, p in allp.items():
            if p in seen:
                raise InstanceConflict(f"resource path alias/duplicate: {role} and {seen[p]} both map to {p}")
            seen[p] = role
        # Leaf paths must be distinct from dirs and not ancestor of another leaf.
        leaves = {k: v for k, v in allp.items() if not k.startswith("dir:")}
        for k, p in leaves.items():
            if p in (self.base_dir, self.log_dir):
                raise InstanceConflict(f"resource path collides with directory: {k} -> {p}")
        leaf_items = list(leaves.items())
        for i, (ka, pa) in enumerate(leaf_items):
            for kb, pb in leaf_items[i + 1:]:
                if pa == pb:
                    raise InstanceConflict(f"resource duplicate: {ka} and {kb} -> {pa}")
                if self._is_within(pa, pb) or self._is_within(pb, pa):
                    raise InstanceConflict(f"resource path nesting conflict: {ka}={pa} vs {kb}={pb}")
        # Only log files (and their stage/backup siblings) may live in log_dir.
        log_allowed = {"final:qemu_log", "final:sv_log", "final:uart_log",
                       "stage:qemu_log", "stage:sv_log", "stage:uart_log",
                       "backup:qemu_log", "backup:sv_log", "backup:uart_log",
                       "pin:backup:qemu_log", "pin:backup:sv_log",
                       "pin:backup:uart_log"}
        for k, p in leaves.items():
            if k not in log_allowed and self._is_within(p, self.log_dir):
                raise InstanceConflict(f"non-log resource inside log_dir: {k}={p} in {self.log_dir}")
            if self._is_within(p, self.log_dir) and k not in log_allowed:
                raise InstanceConflict(f"resource inside log_dir: {k}={p}")
        if self._is_within(self.log_dir, self.base_dir) is False:
            # log_dir outside base is allowed (explicit independent path), but
            # must not contain base_dir.
            if self._is_within(self.base_dir, self.log_dir):
                raise InstanceConflict(f"base_dir inside log_dir: {self.base_dir} in {self.log_dir}")
        elif self.log_dir == self.base_dir:
            raise InstanceConflict("log_dir must differ from base_dir")
        # Socket bind path and staging path must fit sockaddr_un limit.
        for label, p in (("socket", self.socket_path), ("socket_stage", self._stages["socket"])):
            if len(str(p).encode()) >= self.socket_path_limit:
                raise InstanceError(
                    f"Unix socket path too long ({len(str(p).encode())} >= {self.socket_path_limit}): {p}")
        # Existing hardlink/inode aliases among this config's resources.
        inodes = {}
        for role, p in allp.items():
            if role.startswith("dir:"):
                continue
            try:
                st = os.stat(p)
            except (FileNotFoundError, NotADirectoryError):
                continue
            if statmod.S_ISDIR(st.st_mode):
                continue
            ikey = (st.st_dev, st.st_ino)
            if ikey in inodes:
                known_pair = {inodes[ikey], role}
                allowed_pair = (known_pair == {"final:socket", "pin:socket"} or
                                any(known_pair == {f"backup:{r}", f"pin:backup:{r}"}
                                    for r in FINAL_ROLES))
                if not allowed_pair:
                    raise InstanceConflict(
                        f"path alias (same inode) between {inodes[ikey]} and {role}: {p}")
            else:
                inodes[ikey] = role

    @classmethod
    def build(cls, name: str, root, dev_id: int = 0, bridge=None, ram=None,
              socket_path=None, log_dir=None, signature: str = "",
              validate_address_map: bool = True) -> "InstanceConfig":
        if not isinstance(name, str) or not NAME_RE.match(name):
            raise InstanceError(f"invalid instance name: {name!r} (allowed [A-Za-z0-9][A-Za-z0-9_.-]{{0,63}})")
        root_p = Path(root).expanduser().resolve(strict=False)
        base = root_p / name
        bridge_p = _norm_path(bridge, root_p) if bridge is not None else base / "bridge.shm"
        ram_p = _norm_path(ram, root_p) if ram is not None else base / "ram.bin"
        socket_p = _norm_path(socket_path, root_p) if socket_path is not None else base / "bridge.sock"
        log_p = _norm_path(log_dir, root_p) if log_dir is not None else base / "logs"
        manifest_p = base / "instance.json"
        try:
            cfg = hdvsoc_platform.load_config()
            ranges = hdvsoc_platform.validate_map(cfg)
        except Exception as exc:
            if validate_address_map:
                raise InstanceError(f"platform address map validation failed: {exc}") from exc
            cfg = hdvsoc_platform.load_config()
            ranges = hdvsoc_platform._ranges_by_name(cfg)
        ncfg = hdvsoc_platform.normalize_config(cfg)
        inst_defaults = ncfg.get("platform", {}).get("instance", {})
        socket_limit = int(inst_defaults.get("socket_path_limit", 100))
        default_bridge_size = int(inst_defaults.get("bridge_size", 4096))
        if len(str(socket_p).encode()) >= socket_limit:
            raise InstanceError(
                f"Unix socket path too long ({len(str(socket_p).encode())} >= {socket_limit}): {socket_p}")
        map_path = hdvsoc_platform.MAP_PATH
        data = {
            "schema": cls.schema,
            "name": name,
            "root": str(root_p),
            "dev_id": dev_id,
            "bridge_path": str(bridge_p),
            "ram_path": str(ram_p),
            "socket_path": str(socket_p),
            "log_dir": str(log_p),
            "qemu_log": str(log_p / "qemu.log"),
            "sv_log": str(log_p / "sv.log"),
            "uart_log": str(log_p / "uart.log"),
            "manifest_path": str(manifest_p),
            "ram_base": ranges["guest_ram"]["base"],
            "ram_size": ranges["guest_ram"]["size"],
            "proxy_base": ranges["proxy_window"]["base"],
            "proxy_size": ranges["proxy_window"]["size"],
            "address_map_path": str(map_path),
            "address_map_sha256": _sha256_file(map_path),
            "default_bridge_size": default_bridge_size,
            "socket_path_limit": socket_limit,
            "lock_dir": str(GLOBAL_LOCK_ROOT),
            "signature": signature,
        }
        return cls(data)

    @classmethod
    def from_dict(cls, data: dict) -> "InstanceConfig":
        if data.get("schema") != cls.schema:
            raise InstanceError("unsupported instance config schema")
        return cls(data)

    @classmethod
    def from_manifest_file(cls, path) -> "InstanceConfig":
        p = Path(path)
        try:
            data = json.loads(p.read_text())
        except Exception as exc:
            raise InstanceError(f"cannot read manifest {p}: {exc}") from exc
        cfg = data.get("config", data)
        return cls.from_dict(cfg)

    def to_dict(self) -> dict:
        return {
            "schema": self.schema,
            "name": self.name,
            "root": str(self.root),
            "dev_id": self.dev_id,
            "bridge_path": str(self.bridge_path),
            "ram_path": str(self.ram_path),
            "socket_path": str(self.socket_path),
            "log_dir": str(self.log_dir),
            "qemu_log": str(self.qemu_log),
            "sv_log": str(self.sv_log),
            "uart_log": str(self.uart_log),
            "manifest_path": str(self.manifest_path),
            "manifest_stage_path": str(self.manifest_stage_path),
            "ram_base": self.ram_base,
            "ram_size": self.ram_size,
            "proxy_base": self.proxy_base,
            "proxy_size": self.proxy_size,
            "address_map_path": str(self.address_map_path),
            "address_map_sha256": self.address_map_sha256,
            "default_bridge_size": self.default_bridge_size,
            "socket_path_limit": self.socket_path_limit,
            "lock_dir": str(self.lock_dir),
            "aux_paths": {r: {"stage": str(self._stages[r]), "backup": str(self._backups[r])}
                          for r in FINAL_ROLES},
            "socket_pin_path": str(self._socket_pin),
            "resource_paths": {k: str(v) for k, v in self.all_resource_paths().items()},
            "signature": self.signature,
            "session_id": self.session_id,
        }

    def owned_paths(self) -> dict:
        return {
            "base_dir": self.base_dir,
            "log_dir": self.log_dir,
            "bridge_path": self.bridge_path,
            "ram_path": self.ram_path,
            "socket_path": self.socket_path,
            "qemu_log": self.qemu_log,
            "sv_log": self.sv_log,
            "uart_log": self.uart_log,
            "manifest_path": self.manifest_path,
            "socket_pin_path": self._socket_pin,
        }

    def to_env(self) -> dict:
        return {
            "AXI18_INSTANCE_NAME": self.name,
            "AXI18_DEV_ID": str(self.dev_id),
            "AXI18_ROOT": str(self.root),
            "AXI18_BRIDGE": str(self.bridge_path),
            "AXI18_SHM": str(self.bridge_path),
            "AXI18_RAM": str(self.ram_path),
            "AXI18_SOCKET": str(self.socket_path),
            "AXI18_LOG_DIR": str(self.log_dir),
            "AXI18_QEMU_LOG": str(self.qemu_log),
            "AXI18_SV_LOG": str(self.sv_log),
            "AXI18_UART_LOG": str(self.uart_log),
            "AXI18_MANIFEST": str(self.manifest_path),
            "AXI18_RAM_BASE": f"0x{self.ram_base:x}",
            "AXI18_RAM_SIZE": f"0x{self.ram_size:x}",
            "AXI18_PROXY_BASE": f"0x{self.proxy_base:x}",
            "AXI18_PROXY_SIZE": f"0x{self.proxy_size:x}",
            "AXI18_ADDRESS_MAP_SHA256": self.address_map_sha256,
            "AXI18_LOCK_DIR": str(self.lock_dir),
            "DPI_SHM": str(self.bridge_path),
            "DPI_RAM": str(self.ram_path),
            "DPI_RAM_BASE": f"{self.ram_base:x}",
            "DPI_RAM_SIZE": f"{self.ram_size:x}",
            "DPI_DEV": str(self.dev_id),
        }

    def qemu_resource_args(self) -> list:
        return [
            "-object", f"memory-backend-file,id=ram,size={self.ram_size},mem-path={self.ram_path},share=on",
            "-global", f"axi-proxy.shm-path={self.bridge_path}",
        ]

    def sv_plusargs(self) -> list:
        return [
            f"+DPI_SHM={self.bridge_path}",
            f"+DPI_RAM={self.ram_path}",
            f"+DPI_RAM_BASE={self.ram_base:x}",
            f"+DPI_RAM_SIZE={self.ram_size:x}",
            f"+DPI_DEV={self.dev_id}",
        ]

    # ---------------- global lock namespace (CORE-R3-01/02) ----------------
    def _lock_path_for_key(self, key: str) -> Path:
        return self.lock_dir / f"{key}.lock"

    def _lock_specs(self):
        specs = [(self._lock_path_for_key(f"name-{self.name}"), f"name:{self.name}")]
        allp = self.all_resource_paths()
        path_specs = []
        inode_specs = []
        seen_paths = set()
        seen_inodes = set()
        for role in sorted(allp):
            p = allp[role]
            key = _path_lock_key(p)
            if key not in seen_paths:
                seen_paths.add(key)
                path_specs.append((self._lock_path_for_key(key), f"{role}:{p}"))
            if role.startswith("dir:"):
                continue
            try:
                st = os.stat(p)
            except (FileNotFoundError, NotADirectoryError):
                continue
            if statmod.S_ISDIR(st.st_mode):
                continue
            ikey = _inode_key(st)
            if ikey not in seen_inodes:
                seen_inodes.add(ikey)
                inode_specs.append((self._lock_path_for_key(ikey), f"inode:{p}"))
        path_specs.sort(key=lambda x: str(x[0]))
        inode_specs.sort(key=lambda x: str(x[0]))
        return specs + path_specs + inode_specs

    def _acquire_one_lock(self, lock_path: Path, label: str):
        fd = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            raise InstanceConflict(f"instance conflict rejected: {label} is already owned ({lock_path})")
        except Exception:
            os.close(fd)
            raise
        os.ftruncate(fd, 0)
        os.write(fd, f"pid={os.getpid()} label={label}\n".encode())
        self._lock_fds.append(fd)
        self._lock_labels.append(label)
        self._lock_keys.add(lock_path.name)

    def _release_locks(self):
        for fd in self._lock_fds:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except Exception:
                pass
            try:
                os.close(fd)
            except Exception:
                pass
        self._lock_fds = []
        self._lock_labels = []
        self._lock_keys = set()

    def _acquire_locks(self):
        self.lock_dir.mkdir(parents=True, exist_ok=True)
        try:
            for lock_path, label in self._lock_specs():
                if lock_path.name in self._lock_keys:
                    continue
                self._acquire_one_lock(lock_path, label)
        except Exception:
            self._release_locks()
            raise

    def _ensure_inode_lock(self, path: Path):
        try:
            st = os.stat(path)
        except (FileNotFoundError, NotADirectoryError):
            return
        if statmod.S_ISDIR(st.st_mode):
            return
        key = _inode_key(st)
        lock_path = self._lock_path_for_key(key)
        if lock_path.name in self._lock_keys:
            return
        self._acquire_one_lock(lock_path, f"inode:{path}")

    # ---------------- identity / ownership (CORE-R4-02 + CORE-R5-02) ----------------
    def _session_marker_value(self, role: str) -> bytes:
        return f"hdvp-axi18-v1:{self.session_id}:{role}".encode()

    def _set_session_marker(self, path: Path, role: str):
        try:
            os.setxattr(path, SESSION_XATTR, self._session_marker_value(role),
                        follow_symlinks=False)
        except OSError as exc:
            raise InstanceError(
                f"cannot persist session identity on {role}={path} "
                f"(xattr {SESSION_XATTR}): {exc}") from exc

    def _verify_session_marker(self, path: Path, role: str):
        try:
            value = os.getxattr(path, SESSION_XATTR, follow_symlinks=False)
        except OSError as exc:
            if exc.errno == errno.ENODATA:
                return False, "session_marker_missing"
            return False, "session_marker_unreadable"
        if value != self._session_marker_value(role):
            return False, "session_marker_mismatch"
        return True, "ok"

    @staticmethod
    def _identity_of_stat(st):
        return {"dev": int(st.st_dev), "ino": int(st.st_ino),
                "mode": int(statmod.S_IFMT(st.st_mode))}

    def _identity_of_path(self, path: Path):
        try:
            return self._identity_of_stat(os.lstat(path))
        except FileNotFoundError:
            return None

    def _identity_matches(self, path: Path, expected):
        if not expected:
            return False, None
        if not os.path.lexists(path):
            return False, "missing"
        try:
            cur = self._identity_of_path(path)
        except OSError:
            return False, "unreadable"
        return cur == expected, cur

    def _verify_persistent_owner(self, role: str, path: Path, expected_identity):
        """Verify role ownership beyond inode: xattr token for regular files,
        hardlink pin for the Unix socket.  Returns (ok, reason)."""
        if role == "socket":
            pin = self._socket_pin
            if not os.path.lexists(pin):
                return False, "ownership_pin_missing"
            try:
                pin_cur = self._identity_of_path(pin)
            except OSError:
                return False, "ownership_pin_unreadable"
            if pin_cur != expected_identity:
                return False, "ownership_pin_changed"
            return True, "ok"
        ok, reason = self._verify_session_marker(path, role)
        return ok, reason

    def _check_ownership(self, installed_identity, preexisting_identity):
        """Return (conflicts, removable_residual_backups). Never deletes."""
        conflicts = []
        residual = {}
        if not self.session_id or not installed_identity:
            conflicts.append({"role": "manifest", "reason": "missing_identity_metadata"})
            return conflicts, residual
        for role in FINAL_ROLES:
            p = self._finals[role]
            exp = installed_identity.get(role)
            if not exp:
                conflicts.append({"role": role, "path": str(p),
                                  "reason": "missing_recorded_identity"})
            elif os.path.lexists(p):
                cur = self._identity_of_path(p)
                if cur != exp:
                    conflicts.append({"role": role, "path": str(p),
                                      "reason": "identity_changed",
                                      "expected": exp, "actual": cur})
                else:
                    ok_owner, reason = self._verify_persistent_owner(role, p, exp)
                    if not ok_owner:
                        conflicts.append({"role": role, "path": str(p),
                                          "reason": reason})
            elif role == "socket" and os.path.lexists(self._socket_pin):
                # Socket already missing: a leftover pin is removable only if
                # it still points at this session's recorded inode.
                pin_cur = self._identity_of_path(self._socket_pin)
                if pin_cur != exp:
                    conflicts.append({"role": "socket",
                                      "path": str(self._socket_pin),
                                      "reason": "ownership_pin_changed",
                                      "expected": exp, "actual": pin_cur})
            # Missing final file is not a replacement; cleanup may remove the rest.
            # A residual backup is removable only when BOTH the backup file and
            # the hardlink ownership pin created by this session exist and match
            # the recorded pre-existing identity.  A backup path recreated after
            # successful commit has no pin and must conflict+preserve.
            backup = self._backups[role]
            bpin = self._backup_pins[role]
            bexp = preexisting_identity.get(role) if preexisting_identity else None
            if os.path.lexists(backup):
                if not bexp:
                    conflicts.append({"role": f"{role}_backup", "path": str(backup),
                                      "reason": "unexpected_backup_without_preimage"})
                else:
                    bcur = self._identity_of_path(backup)
                    if bcur != bexp:
                        conflicts.append({"role": f"{role}_backup", "path": str(backup),
                                          "reason": "backup_identity_changed",
                                          "expected": bexp, "actual": bcur})
                    elif not os.path.lexists(bpin):
                        conflicts.append({"role": f"{role}_backup", "path": str(backup),
                                          "reason": "backup_ownership_pin_missing",
                                          "expected": bexp, "actual": bcur})
                    else:
                        pcur = self._identity_of_path(bpin)
                        if pcur != bexp:
                            conflicts.append({"role": f"{role}_backup",
                                              "path": str(bpin),
                                              "reason": "backup_ownership_pin_changed",
                                              "expected": bexp, "actual": pcur})
                        else:
                            residual[role] = backup
            elif os.path.lexists(bpin):
                # Pin-only residual (e.g. backup unlink succeeded but pin
                # unlink failed); removable only when it matches the recorded
                # pre-existing identity.
                if not bexp:
                    conflicts.append({"role": f"{role}_backup", "path": str(bpin),
                                      "reason": "unexpected_backup_pin_without_preimage"})
                else:
                    pcur = self._identity_of_path(bpin)
                    if pcur != bexp:
                        conflicts.append({"role": f"{role}_backup",
                                          "path": str(bpin),
                                          "reason": "backup_ownership_pin_changed",
                                          "expected": bexp, "actual": pcur})
                    else:
                        residual[role] = backup
        return conflicts, residual

    def _preserved_paths(self):
        paths = [str(self._finals[r]) for r in FINAL_ROLES if os.path.lexists(self._finals[r])]
        if os.path.lexists(self._socket_pin):
            paths.append(str(self._socket_pin))
        for role in FINAL_ROLES:
            if os.path.lexists(self._backups[role]):
                paths.append(str(self._backups[role]))
            if os.path.lexists(self._backup_pins[role]):
                paths.append(str(self._backup_pins[role]))
        return paths

    # ---------------- preflight / staging / commit / rollback ----------------
    def _fault(self, point: str):
        if self._fault_hook is not None:
            self._fault_hook(point)

    def _check_existing_parent(self, path: Path):
        cur = path
        chain = []
        while cur != cur.parent:
            chain.append(cur)
            cur = cur.parent
        for p in reversed(chain):
            if p == path:
                continue
            if os.path.lexists(p) and not os.path.isdir(p):
                raise InstanceError(f"parent path is not a directory: {p} (for {path})")

    def _preflight(self):
        # Directories must be directories if present; file resources must not
        # be directories; staging/backup paths are protected pre-existing files.
        for role in DIR_ROLES:
            d = self._dirs[role]
            self._check_existing_parent(d)
            if os.path.lexists(d):
                if os.path.islink(d) and not d.is_dir():
                    raise InstanceError(f"{role} is not a directory: {d}")
                if not d.is_dir():
                    raise InstanceError(f"{role} is not a directory: {d}")
        self.preexisting_identity = {}
        for role, p in self._finals.items():
            self._check_existing_parent(p)
            if os.path.lexists(p):
                try:
                    st = os.lstat(p)
                except OSError as exc:
                    raise InstanceError(f"cannot stat resource {role}={p}: {exc}") from exc
                if statmod.S_ISLNK(st.st_mode):
                    raise InstanceError(f"pre-existing {role} path is a symlink, refusing to touch it: {p}")
                if statmod.S_ISDIR(st.st_mode):
                    raise InstanceError(f"pre-existing {role} path is a directory, refusing to touch it: {p}")
                if role in ("bridge", "ram", "qemu_log", "sv_log", "uart_log", "manifest"):
                    if not statmod.S_ISREG(st.st_mode):
                        raise InstanceError(f"pre-existing {role} path is not a regular file: {p} (mode={oct(st.st_mode)})")
                elif role == "socket":
                    if not (statmod.S_ISSOCK(st.st_mode) or statmod.S_ISREG(st.st_mode)):
                        raise InstanceError(f"pre-existing socket path has unsupported type: {p} (mode={oct(st.st_mode)})")
                self.preexisting_identity[role] = self._identity_of_stat(st)
        self._preexisting_socket_pin = False
        pin = self._socket_pin
        self._check_existing_parent(pin)
        if os.path.lexists(pin):
            try:
                pst = os.lstat(pin)
            except OSError as exc:
                raise InstanceError(f"cannot stat socket ownership pin {pin}: {exc}") from exc
            if (statmod.S_ISSOCK(pst.st_mode) and
                    self.preexisting_identity.get("socket") == self._identity_of_stat(pst)):
                # Stale socket + its pin from an earlier instance: allow the
                # new instance to back up/replace the socket and pin safely.
                self._preexisting_socket_pin = True
            else:
                raise InstanceError(
                    f"pre-existing socket ownership pin would be overwritten; refusing: {pin}")
        for role in FINAL_ROLES:
            for kind, p in (("stage", self._stages[role]), ("backup", self._backups[role])):
                self._check_existing_parent(p)
                if os.path.lexists(p):
                    raise InstanceError(f"pre-existing {kind} path for {role} would be overwritten; refusing: {p}")
            bpin = self._backup_pins[role]
            self._check_existing_parent(bpin)
            if os.path.lexists(bpin):
                raise InstanceError(
                    f"pre-existing backup ownership pin for {role} would be overwritten; refusing: {bpin}")
        self._fault("preflight")

    def _ensure_dirs(self):
        needed = [self.base_dir, self.log_dir]
        for p in self._finals.values():
            needed.append(p.parent)
        # Create missing ancestors, recording only directories created here.
        for d in needed:
            cur = d
            chain = []
            while cur != cur.parent and not os.path.lexists(cur):
                chain.append(cur)
                cur = cur.parent
            if os.path.lexists(cur) and not os.path.isdir(cur):
                raise InstanceError(f"parent path is not a directory: {cur}")
            for x in reversed(chain):
                os.mkdir(x, 0o755)
                self._created_dirs.append(x)

    def _signature_bytes(self) -> bytes:
        raw = self.signature.encode()
        return (raw + b"\0" * 8)[:8]

    def _manifest_payload(self) -> dict:
        return {
            "schema": self.schema,
            "state": "active",
            "pid": os.getpid(),
            "created_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "config": self.to_dict(),
            "owned_paths": {k: str(v) for k, v in self.owned_paths().items()},
            "resource_paths": {k: str(v) for k, v in self.all_resource_paths().items()},
            "aux_paths": {r: {"stage": str(self._stages[r]), "backup": str(self._backups[r])}
                          for r in FINAL_ROLES},
            "lock_labels": list(self._lock_labels),
            "qemu_resource_args": self.qemu_resource_args(),
            "sv_plusargs": self.sv_plusargs(),
            "env": self.to_env(),
            "signature_hex": self._signature_bytes().hex(),
            "manifest_schema": 2,
            "session_id": self.session_id,
            "installed_identity": self.installed_identity,
            "preexisting_identity": self.preexisting_identity,
        }

    def _stage_resources(self, bridge_size: int):
        payload = BRIDGE_MAGIC + f"name={self.name}\nsignature={self.signature}\n".encode()
        for role in FINAL_ROLES:
            stage = self._stages[role]
            if role == "bridge":
                f = open(stage, "xb")
                self._staged.add(role)
                with f:
                    f.write(payload)
                    if bridge_size > len(payload):
                        f.truncate(bridge_size)
                self._set_session_marker(stage, role)
                self.installed_identity[role] = self._identity_of_path(stage)
            elif role == "ram":
                sig_bytes = self._signature_bytes()
                f = open(stage, "xb")
                self._staged.add(role)
                with f:
                    f.truncate(self.ram_size)
                    f.seek(0)
                    f.write(sig_bytes)
                    f.seek(self.ram_size - len(sig_bytes))
                    f.write(sig_bytes)
                self._set_session_marker(stage, role)
                self.installed_identity[role] = self._identity_of_path(stage)
            elif role == "socket":
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    s.bind(str(stage))
                    s.listen(2)
                    s.setblocking(False)
                except Exception:
                    s.close()
                    raise
                self._socket = s
                self._staged.add(role)
                self.installed_identity[role] = self._identity_of_path(stage)
            elif role in ("qemu_log", "sv_log", "uart_log"):
                tag = {"qemu_log": "qemu", "sv_log": "sv", "uart_log": "uart"}[role]
                f = open(stage, "x")
                self._staged.add(role)
                with f:
                    f.write(f"[AXI18:{tag}] name={self.name} signature={self.signature}\n")
                self._set_session_marker(stage, role)
                self.installed_identity[role] = self._identity_of_path(stage)
            elif role == "manifest":
                # Manifest is staged last, so all installed identities (including
                # this staged manifest inode) are known and written into it.
                with open(stage, "x+") as f:
                    self._staged.add(role)
                    mid = self._identity_of_stat(os.fstat(f.fileno()))
                    self.installed_identity[role] = mid
                    f.write(json.dumps(self._manifest_payload(), indent=2, sort_keys=True) + "\n")
                self._set_session_marker(stage, role)
            self._fault(f"stage_{role}")
        self._fault("before_commit")

    def _rollback_init(self):
        # Close socket first (stage or final may be renamed/deleted).
        if self._socket is not None:
            try:
                self._socket.close()
            except Exception:
                pass
            self._socket = None
        # Remove the new socket ownership pin if this attempt installed it.
        if self._socket_pin_created:
            try:
                if os.path.lexists(self._socket_pin):
                    if not (os.path.isdir(self._socket_pin) and
                            not os.path.islink(self._socket_pin)):
                        os.unlink(self._socket_pin)
            except FileNotFoundError:
                pass
            self._socket_pin_created = False
        # Remove backup ownership pins created by this attempt before
        # restoring pre-existing files (never touches their user attributes).
        for role in list(getattr(self, "_backup_pins_created", set())):
            bpin = self._backup_pins[role]
            try:
                if os.path.lexists(bpin):
                    if not (os.path.isdir(bpin) and not os.path.islink(bpin)):
                        os.unlink(bpin)
            except FileNotFoundError:
                pass
            self._backup_pins_created.discard(role)
        # Reverse installed finals: restore pre-existing backups or remove our new file.
        for role in reversed(self._committed):
            final = self._finals[role]
            backup = self._backups[role]
            try:
                if os.path.lexists(final):
                    if os.path.isdir(final) and not os.path.islink(final):
                        pass  # never recursively delete a directory
                    else:
                        os.unlink(final)
            except FileNotFoundError:
                pass
            if role in self._backed_up:
                try:
                    os.replace(backup, final)
                except FileNotFoundError:
                    pass
                self._backed_up.discard(role)
        # Backups made but final never installed: restore original final.
        for role in list(self._backed_up):
            final = self._finals[role]
            backup = self._backups[role]
            try:
                os.replace(backup, final)
            except FileNotFoundError:
                pass
            self._backed_up.discard(role)
        # Remove staging resources only if created by this attempt.
        for role in list(self._staged):
            stage = self._stages[role]
            try:
                if os.path.lexists(stage):
                    if os.path.isdir(stage) and not os.path.islink(stage):
                        pass
                    else:
                        os.unlink(stage)
            except FileNotFoundError:
                pass
        self._staged.clear()
        self._committed.clear()
        # Recreate a pre-existing stale socket pin hardlink after restoring
        # the pre-existing socket from backup.
        if self._preexisting_socket_pin and not os.path.lexists(self._socket_pin):
            try:
                if os.path.lexists(self.socket_path):
                    os.link(self.socket_path, self._socket_pin)
            except OSError:
                pass
        # Remove only directories created by this initialization attempt.
        for d in sorted(set(self._created_dirs), key=lambda x: len(str(x)), reverse=True):
            try:
                os.rmdir(d)
            except OSError:
                pass
        self._created_dirs.clear()

    def initialize(self, signature: str = None, bridge_size: int = None) -> "InstanceConfig":
        """Acquire global locks, preflight, stage, backup/replace, or rollback."""
        if bridge_size is None:
            bridge_size = self.default_bridge_size
        if self._initialized:
            raise InstanceError("instance already initialized in this object")
        if signature is not None:
            self.signature = signature
        # Re-validate immediately before lock acquisition (filesystem aliases
        # may have been created since build()).
        self._validate_resources()
        self._acquire_locks()
        self._created_dirs = []
        self._staged = set()
        self._committed = []
        self._backed_up = set()
        self.session_id = uuid.uuid4().hex
        self.installed_identity = {}
        self.preexisting_identity = {}
        self._residual_backups = {}
        self._commit_point_reached = False
        self._preexisting_socket_pin = False
        self._socket_pin_created = False
        self._backup_pins_created = set()
        try:
            self._preflight()
            self._ensure_dirs()
            self._fault("dirs_ready")
            self._stage_resources(bridge_size)
            # Commit: backup pre-existing final files then atomically install
            # staged files; all pre-existing content is restorable on failure.
            for role in FINAL_ROLES:
                final = self._finals[role]
                stage = self._stages[role]
                backup = self._backups[role]
                if os.path.lexists(final):
                    os.replace(final, backup)
                    self._backed_up.add(role)
                    self._fault(f"backup_{role}")
                os.replace(stage, final)
                self._staged.discard(role)
                self._committed.append(role)
                if role == "socket":
                    pin = self._socket_pin
                    if os.path.lexists(pin):
                        if (not self._preexisting_socket_pin or
                                self._identity_of_path(pin) !=
                                self.preexisting_identity.get("socket")):
                            raise InstanceConflict(
                                f"unexpected socket ownership pin appeared before commit: {pin}")
                        os.unlink(pin)
                    os.link(final, pin)
                    self._socket_pin_created = True
                self._fault(f"install_{role}")
                self._ensure_inode_lock(final)
                self._fault(f"lock_{role}")
            # Verify installed identities and persistent session ownership
            # before declaring the commit point.
            for role in FINAL_ROLES:
                ok, cur = self._identity_matches(self._finals[role],
                                                 self.installed_identity.get(role))
                if not ok:
                    raise InstanceConflict(
                        f"installed resource identity verification failed role={role} "
                        f"path={self._finals[role]} expected={self.installed_identity.get(role)} actual={cur}")
                ok_owner, reason = self._verify_persistent_owner(
                    role, self._finals[role], self.installed_identity.get(role))
                if not ok_owner:
                    raise InstanceConflict(
                        f"installed resource persistent ownership verification failed "
                        f"role={role} path={self._finals[role]} reason={reason}")
            self._fault("after_commit")
            # === IRREVERSIBLE COMMIT POINT ===
            # All staged resources are installed, identities verified and locks
            # held.  Never roll back or delete committed resources from here:
            # backup cleanup failures are reported as residual files and can be
            # retried by cleanup(), while both new resources and originals stay
            # intact (old backup is not destroyed before this point).
            self._commit_point_reached = True
            self._initialized = True
            for role in list(self._backed_up):
                backup = self._backups[role]
                bpin = self._backup_pins[role]
                try:
                    os.unlink(backup)
                    self._backed_up.discard(role)
                except FileNotFoundError:
                    self._backed_up.discard(role)
                except OSError as exc:
                    # Pre-existing file was already moved aside; do not tag
                    # its user attributes.  Create a hardlink ownership pin
                    # now (only on the residual-failure path) so cleanup can
                    # prove the residual backup's inode/session provenance
                    # later, even across offline cleanup after inode reuse.
                    pin_err = None
                    try:
                        if os.path.lexists(bpin):
                            pin_err = f"unexpected backup ownership pin path exists: {bpin}"
                        else:
                            os.link(backup, bpin)
                            self._backup_pins_created.add(role)
                    except OSError as link_exc:
                        pin_err = f"backup ownership pin link failed: {link_exc}"
                    err_text = str(exc)
                    if pin_err:
                        err_text += f"; {pin_err}"
                    self._residual_backups[role] = {
                        "path": str(backup),
                        "pin_path": str(bpin),
                        "identity": self.preexisting_identity.get(role),
                        "error": err_text,
                    }
                    self._backed_up.discard(role)
            self._staged.clear()
            self._committed.clear()
            return self
        except Exception:
            if self._commit_point_reached:
                # Post-commit failure must never roll back committed files.
                self._initialized = True
                raise
            try:
                self._rollback_init()
            finally:
                self._release_locks()
                self._initialized = False
            raise

    def _close_socket(self):
        if self._socket is not None:
            try:
                self._socket.close()
            except Exception:
                pass
            self._socket = None

    def residual_backups(self) -> dict:
        return {k: dict(v) for k, v in self._residual_backups.items()}

    def cleanup(self):
        """Cleanup only resources whose current identity matches this session."""
        if not self._initialized:
            raise InstanceError("cleanup requires an initialized instance")
        conflicts, residual = self._check_ownership(
            self.installed_identity, self.preexisting_identity)
        if conflicts:
            self._close_socket()
            self._release_locks()
            self._initialized = False
            return {
                "status": "CONFLICT",
                "name": self.name,
                "conflicts": conflicts,
                "preserved": self._preserved_paths(),
                "retryable": True,
                "reason": "resource identity/session changed; files preserved",
            }
        try:
            self._close_socket()
            removed = []
            # Remove residual backups (verified by identity) only after all
            # final resources were verified above.
            for role, backup in residual.items():
                exp = self.preexisting_identity.get(role)
                bpin = self._backup_pins[role]
                if os.path.lexists(backup):
                    ok, cur = self._identity_matches(backup, exp)
                    if not ok:
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": f"{role}_backup", "path": str(backup),
                                           "reason": "backup_identity_changed",
                                           "expected": exp, "actual": cur}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    if not os.path.lexists(bpin):
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": f"{role}_backup", "path": str(backup),
                                           "reason": "backup_ownership_pin_missing",
                                           "expected": exp, "actual": cur}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    pcur = self._identity_of_path(bpin)
                    if pcur != exp:
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": f"{role}_backup", "path": str(bpin),
                                           "reason": "backup_ownership_pin_changed",
                                           "expected": exp, "actual": pcur}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    try:
                        os.unlink(backup)
                        removed.append(str(backup))
                    except FileNotFoundError:
                        pass
                if os.path.lexists(bpin):
                    pcur = self._identity_of_path(bpin)
                    if pcur != exp:
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": f"{role}_backup", "path": str(bpin),
                                           "reason": "backup_ownership_pin_changed",
                                           "expected": exp, "actual": pcur}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    try:
                        os.unlink(bpin)
                        removed.append(str(bpin))
                    except FileNotFoundError:
                        pass
            for role in FINAL_ROLES:
                p = self._finals[role]
                if os.path.lexists(p):
                    ok, cur = self._identity_matches(p, self.installed_identity.get(role))
                    if not ok:
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": role, "path": str(p),
                                           "reason": "identity_changed_during_cleanup",
                                           "expected": self.installed_identity.get(role),
                                           "actual": cur}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    ok_owner, reason = self._verify_persistent_owner(
                        role, p, self.installed_identity.get(role))
                    if not ok_owner:
                        return {
                            "status": "CONFLICT",
                            "name": self.name,
                            "conflicts": [{"role": role, "path": str(p),
                                           "reason": reason}],
                            "preserved": self._preserved_paths(),
                            "retryable": True,
                        }
                    os.unlink(p)
                    removed.append(str(p))
            if os.path.lexists(self._socket_pin):
                pin_cur = self._identity_of_path(self._socket_pin)
                if pin_cur != self.installed_identity.get("socket"):
                    return {
                        "status": "CONFLICT",
                        "name": self.name,
                        "conflicts": [{"role": "socket", "path": str(self._socket_pin),
                                       "reason": "ownership_pin_changed_during_cleanup",
                                       "expected": self.installed_identity.get("socket"),
                                       "actual": pin_cur}],
                        "preserved": self._preserved_paths(),
                        "retryable": True,
                    }
                os.unlink(self._socket_pin)
                removed.append(str(self._socket_pin))
            for d in sorted({self.log_dir, self.base_dir},
                            key=lambda x: len(str(x)), reverse=True):
                try:
                    os.rmdir(d)
                    removed.append(str(d))
                except OSError:
                    pass
            return {"status": "CLEANED", "name": self.name, "removed": removed,
                    "residual_backups": {k: v["path"] for k, v in self._residual_backups.items()}}
        finally:
            self._release_locks()
            self._initialized = False

    def status(self) -> dict:
        return {
            "initialized": self._initialized,
            "name": self.name,
            "pid": os.getpid(),
            "session_id": self.session_id,
            "lock_dir": str(self.lock_dir),
            "commit_point_reached": self._commit_point_reached,
            "residual_backups": self.residual_backups(),
            "installed_identity": self.installed_identity,
            "paths": {k: str(v) for k, v in self.owned_paths().items()},
        }


def cleanup_from_manifest(manifest_file) -> dict:
    """Offline cleanup: verify current manifest and resource identities after
    acquiring locks; preserve all files and return CONFLICT on any mismatch."""
    p = Path(manifest_file)
    try:
        record1 = json.loads(p.read_text())
    except Exception as exc:
        raise InstanceError(f"cannot read manifest {p}: {exc}") from exc
    cfg = InstanceConfig.from_dict(record1.get("config", record1))
    cfg.session_id = record1.get("session_id", "")
    cfg.installed_identity = dict(record1.get("installed_identity", {}))
    cfg.preexisting_identity = dict(record1.get("preexisting_identity", {}))
    cfg._acquire_locks()
    try:
        # CORE-R4-02: re-read the manifest after locks are held and ensure it
        # was not replaced/changed while we were acquiring ownership.
        try:
            record2 = json.loads(p.read_text())
        except Exception:
            return {"status": "CONFLICT", "name": cfg.name,
                    "conflicts": [{"role": "manifest", "path": str(p),
                                   "reason": "manifest_unreadable_after_lock"}],
                    "preserved": cfg._preserved_paths(), "retryable": True}
        if (record2.get("session_id") != cfg.session_id or
                record2.get("installed_identity") != cfg.installed_identity or
                record2.get("config") != record1.get("config")):
            return {"status": "CONFLICT", "name": cfg.name,
                    "conflicts": [{"role": "manifest", "path": str(p),
                                   "reason": "manifest_changed_after_lock"}],
                    "preserved": cfg._preserved_paths(), "retryable": True}
        conflicts, residual = cfg._check_ownership(cfg.installed_identity,
                                                    cfg.preexisting_identity)
        if conflicts:
            return {"status": "CONFLICT", "name": cfg.name,
                    "conflicts": conflicts, "preserved": cfg._preserved_paths(),
                    "retryable": True,
                    "reason": "resource identity/session changed; files preserved"}
        removed = []
        # Residual backups (if any backup cleanup failed after commit) are
        # removed only after identity verification.
        for role, backup in residual.items():
            exp = cfg.preexisting_identity.get(role)
            bpin = cfg._backup_pins[role]
            if os.path.lexists(backup):
                ok, cur = cfg._identity_matches(backup, exp)
                if not ok:
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": f"{role}_backup",
                                           "path": str(backup),
                                           "reason": "backup_identity_changed",
                                           "expected": exp, "actual": cur}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                if not os.path.lexists(bpin):
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": f"{role}_backup",
                                           "path": str(backup),
                                           "reason": "backup_ownership_pin_missing",
                                           "expected": exp, "actual": cur}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                pcur = cfg._identity_of_path(bpin)
                if pcur != exp:
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": f"{role}_backup",
                                           "path": str(bpin),
                                           "reason": "backup_ownership_pin_changed",
                                           "expected": exp, "actual": pcur}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                try:
                    os.unlink(backup)
                    removed.append(str(backup))
                except FileNotFoundError:
                    pass
            if os.path.lexists(bpin):
                pcur = cfg._identity_of_path(bpin)
                if pcur != exp:
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": f"{role}_backup",
                                           "path": str(bpin),
                                           "reason": "backup_ownership_pin_changed",
                                           "expected": exp, "actual": pcur}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                try:
                    os.unlink(bpin)
                    removed.append(str(bpin))
                except FileNotFoundError:
                    pass
        for role in FINAL_ROLES:
            fp = cfg._finals[role]
            if os.path.lexists(fp):
                ok, cur = cfg._identity_matches(fp, cfg.installed_identity.get(role))
                if not ok:
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": role, "path": str(fp),
                                           "reason": "identity_changed_during_cleanup",
                                           "expected": cfg.installed_identity.get(role),
                                           "actual": cur}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                ok_owner, reason = cfg._verify_persistent_owner(
                    role, fp, cfg.installed_identity.get(role))
                if not ok_owner:
                    return {"status": "CONFLICT", "name": cfg.name,
                            "conflicts": [{"role": role, "path": str(fp),
                                           "reason": reason}],
                            "preserved": cfg._preserved_paths(), "retryable": True}
                os.unlink(fp)
                removed.append(str(fp))
        if os.path.lexists(cfg._socket_pin):
            pin_cur = cfg._identity_of_path(cfg._socket_pin)
            if pin_cur != cfg.installed_identity.get("socket"):
                return {"status": "CONFLICT", "name": cfg.name,
                        "conflicts": [{"role": "socket", "path": str(cfg._socket_pin),
                                       "reason": "ownership_pin_changed_during_cleanup",
                                       "expected": cfg.installed_identity.get("socket"),
                                       "actual": pin_cur}],
                        "preserved": cfg._preserved_paths(), "retryable": True}
            os.unlink(cfg._socket_pin)
            removed.append(str(cfg._socket_pin))
        for d in sorted({cfg.log_dir, cfg.base_dir},
                        key=lambda x: len(str(x)), reverse=True):
            try:
                os.rmdir(d)
                removed.append(str(d))
            except OSError:
                pass
        return {"status": "CLEANED", "name": cfg.name, "removed": removed}
    finally:
        cfg._release_locks()


def generate_config_cli(args) -> int:
    try:
        cfg = InstanceConfig.build(args.name, args.root, dev_id=args.dev_id,
                                   bridge=args.bridge, ram=args.ram,
                                   socket_path=args.socket, log_dir=args.log_dir,
                                   signature=args.signature or "")
    except Exception as exc:
        print(f"AXI18_INSTANCE_ERROR: {exc}", file=sys.stderr)
        return 2
    data = cfg.to_dict()
    text = json.dumps(data, indent=2, sort_keys=True) + "\n"
    if args.json:
        Path(args.json).write_text(text)
    if args.env:
        with open(args.env, "w") as f:
            for k, v in sorted(cfg.to_env().items()):
                f.write(f"{k}={v}\n")
    if not args.json or args.print:
        print(text, end="")
    return 0


def cleanup_cli(args) -> int:
    try:
        result = cleanup_from_manifest(args.manifest)
    except InstanceConflict as exc:
        print(f"AXI18_INSTANCE_CONFLICT: {exc}", file=sys.stderr)
        return 3
    except Exception as exc:
        print(f"AXI18_INSTANCE_ERROR: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(result, sort_keys=True))
    if result.get("status") == "CONFLICT":
        print("AXI18_INSTANCE_CONFLICT: " + str(result.get("conflicts")), file=sys.stderr)
        return 3
    return 0


def main():
    ap = argparse.ArgumentParser(description="AXI-18 instance isolation config/locks")
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("generate")
    g.add_argument("--name", required=True)
    g.add_argument("--root", required=True)
    g.add_argument("--dev-id", type=int, default=0)
    g.add_argument("--bridge")
    g.add_argument("--ram")
    g.add_argument("--socket")
    g.add_argument("--log-dir")
    g.add_argument("--signature", default="")
    g.add_argument("--json")
    g.add_argument("--env")
    g.add_argument("--print", action="store_true")
    g.set_defaults(func=generate_config_cli)
    c = sub.add_parser("cleanup")
    c.add_argument("--manifest", required=True)
    c.set_defaults(func=cleanup_cli)
    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())

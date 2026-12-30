#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""剪映专业版 12.1 本地适配器（DSH 视频生产线 / apps-jianying）。

设计原则
- 不直接改写剪映草稿文件（12.1 的 draft_content.json / draft_meta_info.json 为加密/非明文）。
- 编辑链路只封装剪映自带的 jianying-agent-cli；其 query/plan/validate/apply 依赖宿主注入的
  JIANYING_AGENT_RUNTIME_TOKEN 与 PC 确认，独立进程调用会被拒绝，本适配器不会伪造或绕过。
- 导出链路使用剪映 Hub MCP（JianyingHubMCP runtime-builds 内的 server.mjs --standalone），
  通过真实剪映客户端执行原生导出，默认把状态/日志重定向到插件目录或 --state-dir，避免写用户
  AppData\Local\JianyingHubMCP。
- 打开既有草稿会触发剪映自动保存/加锁，因此在 open/export --open/launch_export 之前默认先
  对草稿目录做全量备份；可用 draft_restore 在关闭剪映后按备份恢复（不恢复 AppData 草稿索引）。
- stdout 最后一行永远是单个 JSON（ASCII 转义，兼容各控制台编码）；失败非零退出。

版本: 0.1.0
"""
from __future__ import annotations

import argparse
import csv
import datetime
import hashlib
import json
import os
import queue
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

ADAPTER_VERSION = "0.1.0"
SCRIPT_DIR = Path(__file__).resolve().parent
PLUGIN_ROOT = SCRIPT_DIR.parents[2]
LOCALAPPDATA = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local"))
DEFAULT_INSTALL_ROOT = Path(os.environ.get("JY_INSTALL_DIR") or (LOCALAPPDATA / "JianyingPro" / "Apps"))
DEFAULT_DRAFT_ROOT = Path(os.environ.get("JY_DRAFT_ROOT") or (Path.home() / "Documents" / "JianyingPro Drafts"))
DEFAULT_USER_DATA = LOCALAPPDATA / "JianyingPro" / "User Data"
DEFAULT_HUB_BUILDS = LOCALAPPDATA / "JianyingHubMCP" / "runtime-builds"
_smoke_candidate = PLUGIN_ROOT.parent / "smoke" / "jianying"
DEFAULT_SMOKE_DIR = _smoke_candidate if _smoke_candidate.parent.exists() else SCRIPT_DIR / ".jy-work"

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_BLOCKED = 3
EXIT_EXPORT_FAILED = 4

CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)

EXPORT_TITLE_BAD = re.compile(r'[<>:"/\\|?*\x00-\x1f]')
EXPORT_RESERVED = re.compile(r"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)", re.I)
ALLOWED_OPERATIONS = [
    "add_track", "remove_track", "update_track", "add_clip", "remove_clip", "update_clip",
    "move_clip", "trim_clip", "split_clip", "add_effect", "remove_effect", "update_effect",
    "add_transition", "remove_transition", "update_transition", "set_timeline_property",
]
PATCH_FIELDS = {
    "op", "type", "trackId", "clipId", "materialId", "sourceTrackId", "targetTrackId",
    "effectId", "transitionId", "property", "text", "resourceUri", "startUs", "durationUs",
    "inUs", "outUs", "index", "trackIndex", "enabled", "value", "params", "properties", "metadata",
}
READ_ONLY_MCP_TOOLS = {
    "get_jianying_installation", "list_projects", "get_jianying_state", "get_jianying_login_state",
    "get_task", "get_agent_sessions", "find_nodes",
}

# ---------------------------------------------------------------------------
# 错误类型 / 日志 / 通用工具
# ---------------------------------------------------------------------------

class UsageError(Exception):
    def __init__(self, message, code="invalid_argument"):
        super().__init__(message)
        self.code = code


class BlockedError(Exception):
    def __init__(self, code, message, **extra):
        super().__init__(message)
        self.code = code
        self.message = message
        self.extra = extra


class McpToolError(Exception):
    def __init__(self, code, message, payload=None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.payload = payload or {}


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def local_stamp():
    return time.strftime("%Y%m%d-%H%M%S")


def decode_best(data: bytes) -> str:
    if data is None:
        return ""
    if isinstance(data, str):
        return data
    for enc in ("utf-8-sig", "utf-8", "gbk"):
        try:
            return data.decode(enc)
        except Exception:
            continue
    return data.decode("utf-8", errors="replace")


class RunLogger:
    def __init__(self, log_dir: Path, command: str):
        self.log_dir = Path(log_dir)
        self.log_dir.mkdir(parents=True, exist_ok=True)
        self.path = self.log_dir / f"{local_stamp()}-{os.getpid()}-{command}.log"
        self._fh = open(self.path, "a", encoding="utf-8")
        self.info("start", command=command, pid=os.getpid(), argv=sys.argv)

    def info(self, event, **fields):
        line = {"ts": utc_now(), "event": event}
        line.update(fields)
        try:
            self._fh.write(json.dumps(line, ensure_ascii=False) + "\n")
            self._fh.flush()
        except Exception:
            pass

    def text(self, message):
        self.info("message", text=str(message))

    def close(self):
        try:
            self._fh.close()
        except Exception:
            pass


def emit(result: dict):
    # ASCII 转义保证 PowerShell/GBK 控制台/管道都能得到合法 JSON
    sys.stdout.write(json.dumps(result, ensure_ascii=True, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def run_process(cmd, timeout=60, cwd=None, env=None, input_bytes=None):
    proc = subprocess.run(
        [str(c) for c in cmd], capture_output=True, timeout=timeout, cwd=str(cwd) if cwd else None,
        env=env, input=input_bytes, creationflags=CREATE_NO_WINDOW,
    )
    return proc.returncode, decode_best(proc.stdout), decode_best(proc.stderr)


def parse_last_json(text):
    if not text:
        return None
    text = text.strip()
    try:
        return json.loads(text)
    except Exception:
        pass
    for line in reversed(text.splitlines()):
        line = line.strip()
        if not line:
            continue
        try:
            return json.loads(line)
        except Exception:
            continue
    return None


def safe_name(value: str, fallback="item"):
    value = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", value or "").strip(" .")
    return value[:80] or fallback


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def dir_manifest(root: Path):
    root = Path(root)
    rows = []
    for dp, _dn, fn in os.walk(root):
        for name in fn:
            p = Path(dp) / name
            rel = p.relative_to(root).as_posix()
            st = p.stat()
            rows.append({"rel": rel, "size": st.st_size, "sha256": sha256_file(p), "mtime_ns": st.st_mtime_ns})
    rows.sort(key=lambda r: r["rel"])
    return rows


def list_processes():
    """tasklist 快照，返回 [{name, pid, session}]，不依赖 psutil。"""
    rows = []
    if os.name != "nt":
        return rows
    try:
        rc, out, _err = run_process(["tasklist", "/FO", "CSV", "/NH"], timeout=20)
        if rc != 0:
            return rows
        for rec in csv.reader(out.splitlines()):
            if len(rec) >= 2 and rec[0] and rec[1].isdigit():
                rows.append({"name": rec[0], "pid": int(rec[1]), "session": rec[2] if len(rec) > 2 else ""})
    except Exception:
        pass
    return rows


def process_summary():
    procs = list_processes()
    def pick(exe):
        return [{"pid": p["pid"]} for p in procs if p["name"].lower() == exe.lower()]
    return {
        "JianyingPro": pick("JianyingPro.exe"),
        "JianyingProTray": pick("JianyingProTray.exe"),
        "node": pick("node.exe"),
    }


def tcp_open(port, host="127.0.0.1", timeout=0.4):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except Exception:
        return False


# ---------------------------------------------------------------------------
# 配置 / 安装发现 / 草稿索引 / Hub MCP 发现
# ---------------------------------------------------------------------------

class Config:
    def __init__(self, args):
        env = os.environ
        self.env = env
        self.args = args
        self.log_dir = Path(getattr(args, "log_dir", None) or env.get("JY_LOG_DIR") or (SCRIPT_DIR / ".jy-logs"))
        self.smoke_dir = Path(getattr(args, "smoke_dir", None) or env.get("JY_SMOKE_DIR") or DEFAULT_SMOKE_DIR)
        self.state_dir = Path(getattr(args, "state_dir", None) or env.get("JY_HUB_STATE_DIR") or (SCRIPT_DIR / ".jy-hub-state"))
        self.runtime_dir = getattr(args, "runtime_dir", None) or env.get("JY_HUB_RUNTIME") or None
        self.install_root = Path(getattr(args, "install_dir", None) or env.get("JY_INSTALL_DIR") or DEFAULT_INSTALL_ROOT)
        self.app_override = getattr(args, "app", None) or env.get("JY_APP") or None
        self.node_override = getattr(args, "node", None) or env.get("JY_NODE") or None
        self.cli_override = getattr(args, "cli", None) or env.get("JY_AGENT_CLI") or None
        self.user_data_dir = Path(env.get("JY_USER_DATA_DIR") or DEFAULT_USER_DATA)
        self.hub_builds_dir = Path(env.get("JY_HUB_BUILDS_DIR") or DEFAULT_HUB_BUILDS)
        self.connect_timeout = float(getattr(args, "call_timeout", None) or env.get("JY_MCP_TIMEOUT") or 90)

    @property
    def copy_root(self) -> Path:
        return self.smoke_dir / "drafts"

    @property
    def backup_root(self) -> Path:
        return self.smoke_dir / "backups"


def _version_key(name: str):
    return tuple(int(x) for x in name.split("."))


def detect_install(cfg: Config, logger: RunLogger):
    root = cfg.install_root
    version_dirs = []
    if root.is_dir():
        for child in root.iterdir():
            if child.is_dir() and re.fullmatch(r"\d+\.\d+\.\d+\.\d+", child.name) and (child / "JianyingPro.exe").is_file():
                version_dirs.append(child)
    version_dirs.sort(key=lambda p: _version_key(p.name), reverse=True)
    chosen = version_dirs[0] if version_dirs else None

    app = None
    if cfg.app_override:
        app = Path(cfg.app_override)
        if app.is_dir():
            app = app / "JianyingPro.exe"
        if chosen is None and app.parent.is_dir() and re.fullmatch(r"\d+\.\d+\.\d+\.\d+", app.parent.name):
            chosen = app.parent
    elif chosen is not None:
        app = chosen / "JianyingPro.exe"

    cli = Path(cfg.cli_override) if cfg.cli_override else (chosen / "jianying-agent-cli.exe" if chosen else None)
    if cli is not None and cli.is_dir():
        cli = cli / "jianying-agent-cli.exe"

    node = Path(cfg.node_override) if cfg.node_override else None
    if node is None and chosen is not None:
        candidate = chosen / "Resources" / "agent_runtime_env" / "cli" / "node" / "bin" / "node.exe"
        if candidate.is_file():
            node = candidate
    if node is None or not node.is_file():
        found = shutil.which("node")
        if found:
            node = Path(found)
    if node is not None and node.is_dir():
        node = node / "node.exe"

    launcher = root / "JianyingPro.exe"
    info = {
        "found": bool(chosen is not None and app is not None and app.is_file()),
        "installRoot": str(root),
        "version": chosen.name if chosen else None,
        "versionDir": str(chosen) if chosen else None,
        "launcher": str(launcher) if launcher.is_file() else None,
        "app": str(app) if app else None,
        "appExists": bool(app and app.is_file()),
        "agentCli": str(cli) if cli else None,
        "agentCliExists": bool(cli and cli.is_file()),
        "node": str(node) if node else None,
        "nodeExists": bool(node and node.is_file()),
        "versionDirs": [p.name for p in version_dirs],
    }
    logger.info("install_detected", **{k: v for k, v in info.items() if k != "versionDirs"})
    return info


def load_draft_index(cfg: Config):
    index_path = cfg.user_data_dir / "Projects" / "com.lveditor.draft" / "root_meta_info.json"
    result = {"indexPath": str(index_path), "exists": index_path.is_file(), "draftRoot": None, "drafts": []}
    if not index_path.is_file():
        return result
    try:
        data = json.loads(index_path.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        result["error"] = f"{type(exc).__name__}: {exc}"
        return result
    entries = []
    roots = {}
    for row in data.get("all_draft_store", []) or []:
        if row.get("tm_draft_removed"):
            continue
        entry = {
            "projectId": row.get("draft_id"),
            "draftName": row.get("draft_name"),
            "draftPath": row.get("draft_fold_path"),
            "modifiedUs": row.get("tm_draft_modified"),
            "durationUs": row.get("tm_duration"),
            "rootPath": row.get("draft_root_path"),
            "isCloud": bool(row.get("draft_is_cloud_temp_draft")),
        }
        entries.append(entry)
        if entry["rootPath"]:
            roots[entry["rootPath"]] = roots.get(entry["rootPath"], 0) + 1
    entries.sort(key=lambda e: (e.get("modifiedUs") or 0), reverse=True)
    result["drafts"] = entries
    if roots:
        result["draftRoot"] = sorted(roots.items(), key=lambda kv: kv[1], reverse=True)[0][0]
    return result


def find_draft_entry(index, project_id=None, name=None):
    matches = index.get("drafts", [])
    if project_id:
        matches = [e for e in matches if e.get("projectId") == project_id]
    if name:
        matches = [e for e in matches if e.get("draftName") == name]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise UsageError(f"草稿匹配到 {len(matches)} 条，请使用 projectId 精确指定", "ambiguous_draft")
    return None


def resolve_draft_source(cfg: Config, source: str):
    index = load_draft_index(cfg)
    p = Path(source)
    if p.is_dir():
        return p.resolve(), None
    entry = find_draft_entry(index, project_id=source) or find_draft_entry(index, name=source)
    if entry and entry.get("draftPath") and Path(entry["draftPath"]).is_dir():
        return Path(entry["draftPath"]).resolve(), entry
    raise UsageError(f"找不到草稿：{source}（既不是目录，也不在剪映项目索引中）", "draft_not_found")


def read_mcp_version(server_path: Path):
    try:
        text = server_path.read_text(encoding="utf-8", errors="replace")
        m = re.search(r'MCP_VERSION\s*=\s*"([^"]+)"', text)
        if m:
            return m.group(1)
    except Exception:
        pass
    return None


def _version_tuple(v):
    return tuple(int(x) for x in re.findall(r"\d+", v or "")) or (0,)


def detect_hub(cfg: Config, install, logger: RunLogger):
    candidates = []
    if cfg.runtime_dir:
        rp = Path(cfg.runtime_dir)
        if (rp / "server.mjs").is_file():
            candidates.append(rp)
        elif rp.is_dir():
            for child in rp.iterdir():
                if child.is_dir() and (child / "server.mjs").is_file():
                    candidates.append(child)
    else:
        for root in (cfg.hub_builds_dir, cfg.state_dir / "runtime-builds"):
            if root.is_dir():
                for child in root.iterdir():
                    if child.is_dir() and (child / "server.mjs").is_file():
                        candidates.append(child)
    seen, builds = set(), []
    for b in candidates:
        key = str(b.resolve()).lower()
        if key in seen:
            continue
        seen.add(key)
        server = b / "server.mjs"
        version = read_mcp_version(server)
        try:
            mtime = max(server.stat().st_mtime, (b / "runtime-manifest.json").stat().st_mtime)
        except Exception:
            mtime = 0
        builds.append({"dir": str(b.resolve()), "buildId": b.name, "mcpVersion": version,
                       "mtime": mtime, "serverBytes": server.stat().st_size})
    builds.sort(key=lambda x: (_version_tuple(x["mcpVersion"]), x["mtime"]), reverse=True)
    selected = builds[0] if builds else None
    node = install.get("node")
    available = bool(selected and node and Path(node).is_file() and (Path(selected["dir"]) / "server.mjs").is_file())
    info = {
        "sourceBuildsDir": str(cfg.hub_builds_dir),
        "builds": builds,
        "selected": selected,
        "node": node,
        "nodeExists": bool(node and Path(node).is_file()),
        "stateDir": str(cfg.state_dir),
        "available": available,
        "startMode": "stdio: node server.mjs --standalone",
        "httpPort19876Listening": tcp_open(19876),
        "note": "每次 CLI 调用按需启动独立 stdio 连接；HUB_MCP_SHARED_STATE 指向插件/冒烟目录，不修改用户 JianyingHubMCP 目录。",
    }
    logger.info("hub_mcp_detected", selected=selected, available=available)
    return info


# ---------------------------------------------------------------------------
# 草稿备份 / 恢复 / 复制（byte-exact，仅整目录副本）
# ---------------------------------------------------------------------------

def backup_draft_dir(source: Path, backup_root: Path, note: str, logger: RunLogger):
    source = Path(source).resolve()
    if not source.is_dir():
        raise UsageError(f"草稿目录不存在：{source}", "draft_not_found")
    backup_root = Path(backup_root)
    backup_root.mkdir(parents=True, exist_ok=True)
    dest = backup_root / f"{safe_name(source.name, 'draft')}-{local_stamp()}"
    suffix = 1
    while dest.exists():
        dest = backup_root / f"{safe_name(source.name, 'draft')}-{local_stamp()}-{suffix}"
        suffix += 1
    shutil.copytree(source, dest, copy_function=shutil.copy2)
    files = dir_manifest(dest)
    manifest = {
        "schema": "jy-draft-backup.v1",
        "draftPath": str(source),
        "draftName": source.name,
        "createdAt": utc_now(),
        "createdBy": f"jy.py {ADAPTER_VERSION}",
        "note": note,
        "files": files,
    }
    manifest_path = dest / "_jy_backup_manifest.json"
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    total = sum(f["size"] for f in files)
    logger.info("draft_backup", source=str(source), backupDir=str(dest), files=len(files), bytes=total)
    return {"backupDir": str(dest), "manifest": str(manifest_path), "fileCount": len(files),
            "bytes": total, "source": str(source), "createdAt": manifest["createdAt"]}


def restore_draft_dir(backup_dir: Path, backup_root: Path, logger: RunLogger, make_safety=True):
    backup_dir = Path(backup_dir).resolve()
    manifest_path = backup_dir / "_jy_backup_manifest.json"
    if not manifest_path.is_file():
        raise UsageError(f"备份缺少 _jy_backup_manifest.json：{backup_dir}", "invalid_backup")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("schema") != "jy-draft-backup.v1":
        raise UsageError("不支持的备份清单 schema", "invalid_backup")
    target = Path(manifest["draftPath"])
    if not target.is_absolute():
        raise UsageError("备份清单里的 draftPath 不是绝对路径", "invalid_backup")
    # 1) 备份自身完整性
    for row in manifest.get("files", []):
        bp = backup_dir / Path(row["rel"])
        if not bp.is_file() or sha256_file(bp) != row["sha256"]:
            raise BlockedError("backup_corrupt", f"备份文件校验失败：{row['rel']}")
    # 2) 剪映必须完全退出，避免恢复时被再次自动保存
    procs = [p for p in list_processes() if p["name"].lower() == "jianyingpro.exe"]
    if procs:
        raise BlockedError("jianying_running", "剪映正在运行，请先完全关闭 JianyingPro.exe（退出到托盘之外）后再恢复草稿。",
                           pids=[p["pid"] for p in procs])
    safety = None
    if make_safety and target.is_dir():
        try:
            safety = backup_draft_dir(target, Path(backup_root) / "pre-restore", "restore 前的当前状态安全快照", logger)
        except Exception as exc:  # noqa: BLE001
            raise BlockedError("safety_backup_failed", f"恢复前无法保存当前状态快照，已中止：{exc}")
    # 3) 删除备份之后新增的文件 + 空目录
    manifest_by_rel = {row["rel"]: row for row in manifest.get("files", [])}
    target.mkdir(parents=True, exist_ok=True)
    current = []
    for dp, _dn, fn in os.walk(target):
        for f in fn:
            current.append((Path(dp) / f).relative_to(target).as_posix())
    removed = sorted(set(current) - set(manifest_by_rel))
    for rel in removed:
        (target / Path(rel)).unlink()
    for dp, _dn, _fn in os.walk(target, topdown=False):
        if Path(dp).resolve() == target.resolve():
            continue
        try:
            if not os.listdir(dp):
                os.rmdir(dp)
        except OSError:
            pass
    # 4) 还原每个原始文件与 mtime
    for rel, row in manifest_by_rel.items():
        dst = target / Path(rel)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(backup_dir / Path(rel), dst)
        os.utime(dst, ns=(row.get("mtime_ns", dst.stat().st_atime_ns), row["mtime_ns"]))
    # 5) 校验
    mismatches, extra = [], []
    now = {}
    for dp, _dn, fn in os.walk(target):
        for f in fn:
            p = Path(dp) / f
            now[p.relative_to(target).as_posix()] = sha256_file(p)
    for rel, row in manifest_by_rel.items():
        if now.get(rel) != row["sha256"]:
            mismatches.append(rel)
    extra = sorted(set(now) - set(manifest_by_rel))
    report = {
        "ok": not mismatches and not extra and len(now) == len(manifest_by_rel),
        "target": str(target), "backupDir": str(backup_dir), "filesRestored": len(manifest_by_rel),
        "filesAfter": len(now), "removedAddedCount": len(removed), "mismatches": mismatches,
        "remainingExtra": extra, "safetyBackup": safety,
        "warnings": ["只恢复草稿目录文件与其 mtime；剪映 AppData 的草稿索引 root_meta_info.json 及缓存/日志不会被回滚。"],
    }
    logger.info("draft_restore", **report)
    return report


# ---------------------------------------------------------------------------
# Hub MCP stdio 客户端
# ---------------------------------------------------------------------------

class HubMcpClient:
    def __init__(self, cfg: Config, install, hub, logger: RunLogger, tag="hub"):
        self.cfg = cfg
        self.install = install
        self.hub = hub
        self.logger = logger
        self.tag = tag
        self.proc = None
        self.q = queue.Queue()
        self.stderr_lines = []
        self.next_id = 0
        self.server_info = None
        self.transcript_path = logger.path.with_name(logger.path.stem + f"-{tag}.jsonl")
        self._tf = open(self.transcript_path, "a", encoding="utf-8")
        self._closed = False

    def _log_event(self, kind, data):
        try:
            text = json.dumps(data, ensure_ascii=False)
            if len(text) > 20000:
                text = text[:20000] + "…(truncated)"
            self._tf.write(json.dumps({"ts": utc_now(), "kind": kind, "data": json.loads(text) if text.endswith("}") else text},
                                      ensure_ascii=False) + "\n")
            self._tf.flush()
        except Exception:
            pass

    def _reader(self, stream, name):
        for line in iter(stream.readline, ""):
            self.q.put((name, line.rstrip("\n")))
        self.q.put((name, None))

    def start(self, timeout=None):
        timeout = timeout or self.cfg.connect_timeout
        node = self.install.get("node")
        selected = self.hub.get("selected") or {}
        build = selected.get("dir")
        app = self.install.get("app")
        if not node or not Path(node).is_file():
            raise BlockedError("node_not_found", "找不到可用 Node（可设置 JY_NODE 或 --node）。")
        if not build or not (Path(build) / "server.mjs").is_file():
            raise BlockedError("hub_mcp_runtime_not_found",
                               "找不到 JianyingHubMCP runtime-builds（需要本机使用过豆包/剪映 MCP 连接器，或用 --runtime-dir 指定）。")
        if not app or not Path(app).is_file():
            raise BlockedError("jianying_not_found", f"剪映主程序不存在：{app}")
        state = Path(self.cfg.state_dir)
        state.mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        env["HUB_MCP_SHARED_STATE"] = str(state)
        env["HUB_MCP_APPLICATION"] = str(app)
        env["HUB_MCP_LOG_ROOT"] = str(state / "logs")
        self.env = env
        self._log_event("spawn", {"node": node, "server": str(Path(build) / "server.mjs"), "state": str(state)})
        self.proc = subprocess.Popen(
            [str(node), str(Path(build) / "server.mjs"), "--standalone"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            cwd=str(SCRIPT_DIR), env=env, text=True, encoding="utf-8", errors="replace", bufsize=1,
            creationflags=CREATE_NO_WINDOW,
        )
        threading.Thread(target=self._reader, args=(self.proc.stdout, "out"), daemon=True).start()
        threading.Thread(target=self._reader, args=(self.proc.stderr, "err"), daemon=True).start()
        init = self.request("initialize", {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "dsh-jianying-adapter", "version": ADAPTER_VERSION},
        }, timeout=timeout)
        if "error" in init:
            raise McpToolError("mcp_initialize_failed", json.dumps(init["error"], ensure_ascii=False))
        self.server_info = (init.get("result") or {}).get("serverInfo") or {}
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
        self.logger.info("hub_mcp_started", serverInfo=self.server_info, transcript=str(self.transcript_path))
        return init.get("result") or {}

    def send(self, obj):
        if self.proc is None or self.proc.poll() is not None:
            raise BlockedError("hub_mcp_not_running", "Hub MCP 进程未运行")
        self.proc.stdin.write(json.dumps(obj, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def request(self, method, params, timeout=90):
        self.next_id += 1
        rid = self.next_id
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                tag, line = self.q.get(timeout=0.5)
            except queue.Empty:
                if self.proc.poll() is not None:
                    raise BlockedError("hub_mcp_exited", f"Hub MCP 提前退出 code={self.proc.returncode}",
                                       stderr_tail=self.stderr_lines[-5:])
                continue
            if line is None:
                continue
            if tag == "err":
                self.stderr_lines.append(line[:2000])
                self._log_event("stderr", line[:2000])
                continue
            try:
                msg = json.loads(line)
            except Exception:
                self._log_event("stdout_nonjson", line[:2000])
                continue
            if msg.get("id") == rid:
                self._log_event("response", {"id": rid, "method": method, "params": params, "message": msg})
                return msg
            self._log_event("notification", msg)
        raise BlockedError("hub_mcp_timeout", f"等待 Hub MCP {method} 响应超时（{timeout}s）")

    def call_tool(self, name, arguments, timeout=None):
        timeout = timeout or self.cfg.connect_timeout
        msg = self.request("tools/call", {"name": name, "arguments": arguments or {}}, timeout=timeout)
        if "error" in msg:
            return {"ok": False, "rpcError": msg["error"], "isError": True, "structured": None, "content": None, "raw": msg}
        res = msg.get("result") or {}
        sc = res.get("structuredContent")
        content = res.get("content")
        if sc is None and isinstance(content, list):
            for item in content:
                if isinstance(item, dict) and item.get("type") == "text":
                    parsed = parse_last_json(item.get("text", ""))
                    if parsed is not None:
                        sc = parsed
                    break
        ok = not res.get("isError", False)
        return {"ok": ok, "isError": bool(res.get("isError", False)), "structured": sc, "content": content, "raw": msg}

    def list_tools(self, timeout=45):
        msg = self.request("tools/list", {}, timeout=timeout)
        if "error" in msg:
            raise McpToolError("mcp_tools_list_failed", json.dumps(msg["error"], ensure_ascii=False))
        return (msg.get("result") or {}).get("tools") or []

    def close(self):
        if self._closed:
            return
        self._closed = True
        try:
            if self.proc is not None:
                try:
                    self.proc.stdin.close()
                except Exception:
                    pass
                try:
                    self.proc.wait(timeout=6)
                except Exception:
                    try:
                        self.proc.kill()
                    except Exception:
                        pass
        finally:
            try:
                self._tf.close()
            except Exception:
                pass


def mcp_error_summary(call_result):
    sc = call_result.get("structured") or {}
    rpc = call_result.get("rpcError") or {}
    code = sc.get("code") or sc.get("error") or rpc.get("code") or "mcp_tool_error"
    message = sc.get("message") or sc.get("error") or rpc.get("message") or "Hub MCP 工具调用失败"
    if isinstance(message, (dict, list)):
        message = json.dumps(message, ensure_ascii=False)
    return str(code), str(message)


def ensure_tool_ok(call_result, name):
    if call_result.get("ok"):
        return call_result.get("structured")
    code, message = mcp_error_summary(call_result)
    raise McpToolError(code, f"{name}: {message}", payload={"tool": name, "result": call_result})


# ---------------------------------------------------------------------------
# 草稿 patch 本地结构 lint（仅辅助；不能替代官方 validate）
# ---------------------------------------------------------------------------

def lint_draft_patch(artifact):
    errors, warnings = [], []
    if not isinstance(artifact, dict):
        return {"ok": False, "errors": ["顶层必须是 JSON 对象"], "warnings": []}
    if artifact.get("type") != "draft_patch":
        errors.append('顶层 "type" 必须为 "draft_patch"（validate-patch 官方入口的必需字段）')
    base = artifact.get("baseRevision")
    if not isinstance(base, int) or isinstance(base, bool) or base < 0:
        errors.append("baseRevision 必须是非负整数")
    if not isinstance(artifact.get("targetProjectId"), str):
        errors.append("targetProjectId 必须是字符串")
    if not isinstance(artifact.get("runId"), str):
        errors.append("runId 必须是字符串")
    ops = artifact.get("operations")
    if not isinstance(ops, list):
        errors.append("operations 必须是数组")
    else:
        for i, op in enumerate(ops):
            if not isinstance(op, dict):
                errors.append(f"operations[{i}] 必须是对象")
                continue
            name = op.get("op")
            if not isinstance(name, str):
                errors.append(f"operations[{i}].op 必须是字符串")
            elif name not in ALLOWED_OPERATIONS:
                errors.append(f"operations[{i}].op 不受支持：{name}")
            for key, value in op.items():
                if key not in PATCH_FIELDS:
                    errors.append(f"operations[{i}].{key} 不在已知字段集合中（可能被 CLI 拒绝）")
                elif key == "enabled":
                    if not isinstance(value, bool):
                        errors.append(f"operations[{i}].enabled 必须是 boolean")
                elif key in ("startUs", "durationUs", "inUs", "outUs", "index", "trackIndex"):
                    if not isinstance(value, int) or isinstance(value, bool) or value < 0:
                        errors.append(f"operations[{i}].{key} 必须是非负整数")
                elif key in ("params", "properties", "metadata", "value"):
                    if value is None:
                        errors.append(f"operations[{i}].{key} 不能为 null")
                elif not isinstance(value, str):
                    errors.append(f"operations[{i}].{key} 必须是字符串")
    lyra = artifact.get("lyraCommands")
    if lyra is not None:
        if not isinstance(lyra, list):
            errors.append("lyraCommands 必须是数组")
        else:
            for i, cmd in enumerate(lyra):
                if not isinstance(cmd, dict):
                    errors.append(f"lyraCommands[{i}] 必须是对象")
                    continue
                if cmd.get("subcommand") not in ("edit", "extract"):
                    errors.append(f"lyraCommands[{i}].subcommand 必须是 edit 或 extract")
                args = cmd.get("args")
                if not isinstance(args, list) or any(not isinstance(a, str) for a in args):
                    errors.append(f"lyraCommands[{i}].args 必须是字符串数组")
                else:
                    for a in args:
                        if a in ("--ref", "--minidraft"):
                            errors.append(f"lyraCommands[{i}] 不允许使用 {a}")
    known = {"type", "baseRevision", "targetProjectId", "runId", "operations", "lyraCommands",
             "lyraDraftRef", "schemaVersion", "patchType"}
    extra = sorted(set(artifact) - known)
    if extra:
        warnings.append("顶层存在未知字段（未验证是否被接受）：" + ", ".join(extra))
    return {"ok": not errors, "errors": errors, "warnings": warnings}


# ---------------------------------------------------------------------------
# jianying-agent-cli 封装
# ---------------------------------------------------------------------------

def resolve_input_arg(value: str, log_dir: Path) -> Path:
    p = Path(value)
    if p.is_file():
        return p.resolve()
    text = (value or "").strip()
    if text.startswith("{") or text.startswith("["):
        log_dir.mkdir(parents=True, exist_ok=True)
        f = log_dir / f"input-{local_stamp()}-{os.getpid()}-{uuid.uuid4().hex[:6]}.json"
        f.write_text(text, encoding="utf-8")
        return f
    raise UsageError(f"--input 既不是存在的文件也不是内联 JSON：{value}", "input_not_found")


def run_agent_cli(cfg: Config, install, subcommand: str, args, logger: RunLogger, draft_copy_path=None):
    cli = install.get("agentCli")
    if not cli or not Path(cli).is_file():
        raise BlockedError("agent_cli_not_found", f"找不到 jianying-agent-cli.exe：{cli}")
    input_file = resolve_input_arg(args.input, cfg.log_dir)
    output_file = Path(args.output).resolve() if getattr(args, "output", None) else None
    cmd = [str(cli), "draft", subcommand, "--input", str(input_file)]
    if output_file:
        cmd += ["--output", str(output_file)]
    if getattr(args, "project_id", None):
        cmd += ["--project-id", args.project_id]
    logger.info("agent_cli_invoke", subcommand=subcommand, cmd=cmd, runtimeTokenPresent=bool(os.environ.get("JIANYING_AGENT_RUNTIME_TOKEN")))
    try:
        rc, out, err = run_process(cmd, timeout=float(getattr(args, "cli_timeout", 120) or 120))
    except subprocess.TimeoutExpired:
        raise BlockedError("agent_cli_timeout", f"jianying-agent-cli draft {subcommand} 超时")
    parsed = parse_last_json(out)
    output_parsed = None
    if output_file and output_file.is_file():
        try:
            output_parsed = json.loads(output_file.read_text(encoding="utf-8-sig"))
        except Exception:
            output_parsed = None
    payload = {
        "subcommand": subcommand, "inputFile": str(input_file), "outputFile": str(output_file) if output_file else None,
        "exitCode": rc, "cliResult": parsed if parsed is not None else output_parsed,
        "stdout": out.strip()[:6000], "stderr": err.strip()[:6000],
        "runtimeTokenPresent": bool(os.environ.get("JIANYING_AGENT_RUNTIME_TOKEN")),
    }
    cli_code = None
    cli_msg = None
    if isinstance(payload["cliResult"], dict):
        cli_code = payload["cliResult"].get("code")
        cli_msg = payload["cliResult"].get("message")
    blocked = False
    if rc != 0 or (isinstance(payload["cliResult"], dict) and payload["cliResult"].get("ok") is False):
        blob = f"{cli_code or ''} {cli_msg or ''} {err or ''}"
        if ("RUNTIME_TOKEN" in blob) or ("PERMISSION_DENIED" in blob) or ("PC confirmation" in blob) or ("lyra-cli" in blob) or ("宿主" in blob):
            blocked = True
        payload["error"] = {"code": str(cli_code or "agent_cli_failed"), "message": str(cli_msg or err.strip() or f"exit {rc}")}
        if blocked:
            payload["blocked"] = {
                "reason": "host_runtime_required",
                "hint": "jianying-agent-cli 的草稿读写命令只能在剪映/宿主 Agent 运行时内执行：宿主注入 JIANYING_AGENT_RUNTIME_TOKEN，apply 还需 --project-id、PC 确认与可用 lyra-cli。独立进程与适配器不会伪造令牌或绕过授权；请改用剪映界面/CUA，或在剪映 Agent 宿主内调用本适配器。",
            }
        else:
            payload["blocked"] = False
    else:
        payload["blocked"] = False
    if subcommand == "validate-patch":
        try:
            raw = json.loads(input_file.read_text(encoding="utf-8-sig"))
            artifact = raw.get("draft_patch") if isinstance(raw, dict) and isinstance(raw.get("draft_patch"), dict) and raw.get("type") != "draft_patch" else raw
            payload["localLint"] = lint_draft_patch(artifact)
        except Exception as exc:  # noqa: BLE001
            payload["localLint"] = {"ok": False, "errors": [f"无法解析输入 JSON：{exc}"], "warnings": []}
    logger.info("agent_cli_result", exitCode=rc, cliCode=cli_code, cliMessage=cli_msg, blocked=bool(payload["blocked"]))
    if blocked:
        return EXIT_BLOCKED, payload
    if rc != 0 or payload.get("error"):
        return EXIT_ERROR, payload
    return EXIT_OK, payload


# ---------------------------------------------------------------------------
# 命令实现
# ---------------------------------------------------------------------------

def cmd_probe(args, cfg, logger):
    install = detect_install(cfg, logger)
    index = load_draft_index(cfg)
    hub = detect_hub(cfg, install, logger)
    procs = process_summary()
    cli_version = None
    if install.get("agentCliExists"):
        try:
            rc, out, _err = run_process([install["agentCli"], "--version"], timeout=15)
            cli_version = (out or "").strip().splitlines()[0] if rc == 0 and out.strip() else None
        except Exception:
            cli_version = None
    node_version = None
    if install.get("nodeExists"):
        try:
            rc, out, _err = run_process([install["node"], "--version"], timeout=15)
            node_version = out.strip() if rc == 0 else None
        except Exception:
            node_version = None
    hub["probe"] = {"requested": bool(getattr(args, "probe_mcp", False)), "ok": None}
    if getattr(args, "probe_mcp", False):
        if not hub.get("available"):
            hub["probe"] = {"ok": False, "error": "hub_mcp_not_available"}
        else:
            client = HubMcpClient(cfg, install, hub, logger, tag="probe")
            try:
                client.start()
                tools = client.list_tools()
                names = [t.get("name") for t in tools]
                hub["probe"] = {"ok": True, "toolCount": len(names), "tools": names,
                                "serverInfo": client.server_info,
                                "transcript": str(client.transcript_path)}
            except Exception as exc:  # noqa: BLE001
                hub["probe"] = {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
            finally:
                client.close()
    ok = bool(install.get("found"))
    payload = {
        "adapterVersion": ADAPTER_VERSION,
        "capabilities": {
            "agentCliDraft": "blocked_without_host_runtime_token",
            "hubMcpExportEditor": bool(hub.get("available")),
            "hubMcpTools": hub.get("probe", {}).get("toolCount") if hub.get("probe", {}).get("ok") else None,
        },
        "jianying": {**install, "agentCliVersion": cli_version, "nodeVersion": node_version},
        "processes": procs,
        "drafts": {
            "indexPath": index.get("indexPath"), "indexExists": index.get("exists"),
            "draftRoot": index.get("draftRoot") or str(DEFAULT_DRAFT_ROOT),
            "count": len(index.get("drafts", [])),
            "recent": index.get("drafts", [])[:12],
        },
        "hubMcp": hub,
        "agentCli": {
            "runtimeTokenPresent": bool(os.environ.get("JIANYING_AGENT_RUNTIME_TOKEN")),
            "note": "仅报告环境变量是否存在，不读取/输出令牌值。",
        },
        "warnings": [] if ok else ["未找到剪映专业知识版安装（JianyingPro.exe）。可用 --install-dir 或 JY_INSTALL_DIR 指定。"],
    }
    return (EXIT_OK if ok else EXIT_USAGE), payload


def cmd_list_projects(args, cfg, logger):
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    client = HubMcpClient(cfg, install, hub, logger, tag="projects")
    try:
        client.start()
        call_args = {}
        if args.query:
            call_args["query"] = args.query
        if args.kind:
            call_args["kind"] = args.kind
        if args.page_size:
            call_args["pageSize"] = args.page_size
        if args.cursor:
            call_args["cursor"] = args.cursor
        res = client.call_tool("list_projects", call_args, timeout=120)
        sc = ensure_tool_ok(res, "list_projects")
        return EXIT_OK, {"projects": sc, "request": call_args,
                         "warnings": ["list_projects 会在剪映未运行时启动剪映主程序；不会打开草稿。"],
                         "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
    finally:
        client.close()


def cmd_state(args, cfg, logger):
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    client = HubMcpClient(cfg, install, hub, logger, tag="state")
    try:
        client.start()
        res = client.call_tool("get_jianying_state", {"kind": args.kind}, timeout=120)
        sc = ensure_tool_ok(res, "get_jianying_state")
        fields = ["ready", "projectId", "projectName", "timelineId", "timelineName", "agentReady",
                  "agentSessionReady", "nativePid", "error", "kind", "browser", "host", "native"]
        summary = {k: sc.get(k) for k in fields if isinstance(sc, dict) and k in sc}
        return EXIT_OK, {"state": summary, "request": {"kind": args.kind},
                         "warnings": ["get_jianying_state 会在剪映未运行时启动剪映主程序。"],
                         "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
    finally:
        client.close()


def _wait_editor_ready(client, project_id, timeout, logger, fail_on_other=True):
    deadline = time.time() + timeout
    last = {}
    while True:
        res = client.call_tool("get_jianying_state", {"kind": "editor"}, timeout=60)
        sc = ensure_tool_ok(res, "get_jianying_state")
        last = sc if isinstance(sc, dict) else {}
        snapshot = {k: last.get(k) for k in ("ready", "projectId", "projectName", "timelineId", "timelineName",
                                              "agentReady", "agentSessionReady", "nativePid", "error")}
        logger.info("editor_state", **snapshot)
        if last.get("ready") and last.get("projectId") == project_id:
            return True, snapshot
        if last.get("projectId") and last.get("projectId") != project_id:
            if fail_on_other:
                raise BlockedError("project_switch_required",
                                   f"剪映当前打开的是另一个工程 {last.get('projectId')}；适配器不会自动切换草稿。请先关闭该工程或由用户确认切换。",
                                   state=snapshot)
            return False, snapshot
        if time.time() > deadline:
            raise BlockedError("project_not_ready_timeout", "等待剪映打开目标工程超时。", state=snapshot)
        time.sleep(2.0)


def cmd_open_project(args, cfg, logger):
    if not getattr(args, "confirm", False):
        raise UsageError("open_project 会打开真实草稿并可能触发剪映自动保存，必须显式传 --confirm。", "confirmation_required")
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    index = load_draft_index(cfg)
    entry = find_draft_entry(index, project_id=args.project_id)
    backup = None
    warnings = []
    if not getattr(args, "no_backup", False):
        if not entry or not entry.get("draftPath") or not Path(entry["draftPath"]).is_dir():
            raise BlockedError("backup_required", "在剪映项目索引中找不到该 projectId 对应的本地草稿目录，无法先备份；已中止（如确认风险可加 --no-backup）。")
        backup = backup_draft_dir(Path(entry["draftPath"]), Path(args.backup_root) if args.backup_root else cfg.backup_root,
                                  "open_project 前自动备份", logger)
        warnings.append("打开既有草稿会让剪映自动保存/加锁；已备份，关闭剪映后可用 draft_restore 恢复草稿目录。")
    else:
        warnings.append("已按 --no-backup 跳过备份；打开草稿可能导致剪映自动保存修改。")
    client = HubMcpClient(cfg, install, hub, logger, tag="open")
    try:
        client.start()
        res = client.call_tool("open_project", {"kind": "editor", "projectId": args.project_id}, timeout=120)
        sc = ensure_tool_ok(res, "open_project")
        ready, snapshot = _wait_editor_ready(client, args.project_id, float(args.ready_timeout or 90), logger)
        return EXIT_OK, {"openResult": sc, "state": snapshot, "backup": backup, "draft": entry,
                         "warnings": warnings, "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
    finally:
        client.close()


def validate_export_title(title):
    if not isinstance(title, str) or not title or len(title) > 180:
        raise UsageError("title 必须为 1–180 个字符且不含扩展名。", "invalid_export_title")
    if EXPORT_TITLE_BAD.search(title) or title.rstrip() != title or title.endswith(".") or EXPORT_RESERVED.search(title):
        raise UsageError("title 含非法文件名字符/结尾空格/保留名，剪映拒绝导出。", "invalid_export_title")


def ffprobe_summary(path: Path):
    exe = shutil.which("ffprobe")
    if not exe:
        return None
    rc, out, err = run_process([exe, "-v", "error", "-print_format", "json", "-show_format", "-show_streams",
                                "-count_frames", str(path)], timeout=120)
    if rc != 0:
        return {"ok": False, "error": err.strip()[:1000]}
    try:
        data = json.loads(out)
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": f"ffprobe JSON 解析失败：{exc}"}
    streams = []
    for st in data.get("streams", []) or []:
        streams.append({k: st.get(k) for k in ("index", "codec_type", "codec_name", "width", "height",
                                               "r_frame_rate", "avg_frame_rate", "duration", "sample_rate",
                                               "channels", "nb_frames", "nb_read_frames") if k in st})
    fmt = data.get("format", {}) or {}
    return {"ok": True, "format": {k: fmt.get(k) for k in ("format_name", "duration", "size", "bit_rate", "nb_streams") if k in fmt},
            "streams": streams}


def cmd_export(args, cfg, logger):
    if not getattr(args, "confirm", False):
        raise UsageError("export/render 会启动剪映真实导出，必须显式传 --confirm（仅在用户明确要求导出时）。", "confirmation_required")
    title = args.title or f"jianying-export-{local_stamp()}"
    validate_export_title(title)
    if not args.project_id:
        raise UsageError("--project-id 必填（来自 list_projects/drafts）。", "invalid_argument")
    if not args.output_dir:
        raise UsageError("--output-dir 必填（导出目录绝对/相对路径均可，适配器会转成绝对路径）。", "invalid_argument")
    if args.request_id:
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", args.request_id):
            raise UsageError("--request-id 只能包含 A-Za-z0-9_-，长度 1–128。", "invalid_argument")
        request_id = args.request_id
    else:
        request_id = str(uuid.uuid4())
    output_dir = Path(args.output_dir).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    export_args = {"projectId": args.project_id, "requestId": request_id, "confirmed": True,
                   "title": title, "directory": str(output_dir), "format": args.format}
    if args.resolution:
        export_args["resolution"] = args.resolution
    if args.frame_rate is not None:
        export_args["frameRate"] = args.frame_rate
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    index = load_draft_index(cfg)
    entry = find_draft_entry(index, project_id=args.project_id)
    backup = None
    warnings = []
    steps = []
    client = HubMcpClient(cfg, install, hub, logger, tag="export")
    try:
        client.start()
        state_res = client.call_tool("get_jianying_state", {"kind": "editor"}, timeout=120)
        state = ensure_tool_ok(state_res, "get_jianying_state") or {}
        already = bool(state.get("ready") and state.get("projectId") == args.project_id)
        want_open = bool(getattr(args, "open", False)) or (args.command == "launch_export" and not getattr(args, "no_open", False))
        if not already:
            if state.get("projectId") and state.get("projectId") != args.project_id:
                raise BlockedError("project_switch_required",
                                   f"剪映当前打开的是另一个工程 {state.get('projectId')}；适配器不会自动切换，请先关闭或由用户确认切换。")
            if not want_open:
                raise BlockedError("project_not_open",
                                   "目标工程当前未在剪映中打开且 ready 不满足；请加 --open（会先备份草稿再打开）或先运行 open_project。")
            if not getattr(args, "no_backup", False):
                if not entry or not entry.get("draftPath") or not Path(entry["draftPath"]).is_dir():
                    raise BlockedError("backup_required", "无法在本地索引定位该工程草稿目录以做打开前备份；已中止（确认风险可加 --no-backup）。")
                backup = backup_draft_dir(Path(entry["draftPath"]), Path(args.backup_root) if args.backup_root else cfg.backup_root,
                                          "export --open 前自动备份", logger)
                warnings.append("打开既有草稿会让剪映自动保存/加锁；已先备份，关闭剪映后可用 draft_restore 恢复草稿目录。")
            else:
                warnings.append("已按 --no-backup 跳过备份；打开草稿可能导致剪映自动保存修改。")
            opened = client.call_tool("open_project", {"kind": "editor", "projectId": args.project_id}, timeout=120)
            open_sc = ensure_tool_ok(opened, "open_project")
            steps.append({"tool": "open_project", "ok": True})
            logger.info("open_project_ok", projectId=args.project_id)
            ready, snapshot = _wait_editor_ready(client, args.project_id, float(args.ready_timeout or 120), logger)
            steps.append({"tool": "get_jianying_state", "ok": True, "state": snapshot})
        else:
            logger.info("export_project_already_open", projectId=args.project_id)
        # 正式导出 + 轮询
        deadline = time.time() + float(args.export_timeout or 900)
        last_result = None
        last_sc = {}
        while True:
            res = client.call_tool("export_video", export_args, timeout=120)
            last_result = res
            if res.get("rpcError") and not res.get("content"):
                code, message = mcp_error_summary(res)
                raise BlockedError(code, message, export={"args": export_args})
            sc = res.get("structured") or {}
            last_sc = sc if isinstance(sc, dict) else {}
            logger.info("export_poll", isError=res.get("isError"), status=last_sc.get("status"),
                        terminal=last_sc.get("terminal"), videoPath=last_sc.get("videoPath"),
                        error=last_sc.get("error"), message=last_sc.get("message"))
            if res.get("isError"):
                code, message = mcp_error_summary(res)
                payload = {"request": export_args, "blockedOrError": {"code": code, "message": message},
                           "backup": backup, "steps": steps, "warnings": warnings,
                           "exportResult": last_sc, "serverInfo": client.server_info,
                           "transcript": str(client.transcript_path)}
                hint = sc.get("loginAction") or sc.get("loginReward") or sc.get("code")
                if hint:
                    payload["blockedOrError"]["hint"] = hint if isinstance(hint, str) else json.dumps(hint, ensure_ascii=False)[:1000]
                return EXIT_EXPORT_FAILED, payload
            status = last_sc.get("status")
            if last_sc.get("terminal") is True or status in ("completed", "failed", "cancelled", "partial"):
                break
            if time.time() > deadline:
                return EXIT_BLOCKED, {"request": export_args, "blockedOrError": {"code": "export_timeout", "message": "等待剪映导出完成超时；导出可能仍在进行，请勿盲目重复启动。", "last": last_sc},
                                      "backup": backup, "steps": steps, "warnings": warnings,
                                      "exportResult": last_sc, "serverInfo": client.server_info,
                                      "transcript": str(client.transcript_path)}
            hb = last_sc.get("heartbeat") or {}
            poll = (hb.get("pollAfterMs") or 3000) / 1000.0
            time.sleep(max(1.0, min(poll, 5.0)))
        status = last_sc.get("status")
        if status != "completed" and not (last_sc.get("terminal") and last_sc.get("videoPath")):
            return EXIT_EXPORT_FAILED, {"request": export_args, "blockedOrError": {"code": str(last_sc.get("code") or f"export_{status or 'failed'}"), "message": last_sc.get("message") or "剪映导出未成功完成"},
                                        "backup": backup, "steps": steps, "warnings": warnings,
                                        "exportResult": last_sc, "serverInfo": client.server_info,
                                        "transcript": str(client.transcript_path)}
        video_path = last_sc.get("videoPath")
        file_info = None
        if video_path:
            vp = Path(video_path)
            if vp.is_file():
                file_info = {"path": str(vp), "size": vp.stat().st_size, "sha256": sha256_file(vp)}
        if not file_info or file_info["size"] <= 0:
            return EXIT_EXPORT_FAILED, {"request": export_args, "blockedOrError": {"code": "native_export_failed", "message": "导出返回 completed 但输出文件不存在或为空"},
                                        "backup": backup, "steps": steps, "warnings": warnings, "exportResult": last_sc,
                                        "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
        ffprobe = ffprobe_summary(Path(video_path))
        payload = {"request": export_args, "status": status, "terminal": True, "videoPath": video_path,
                   "file": file_info, "ffprobe": ffprobe, "exportResult": last_sc, "backup": backup,
                   "steps": steps, "warnings": warnings, "serverInfo": client.server_info,
                   "transcript": str(client.transcript_path),
                   "hubRuntime": hub.get("selected")}
        return EXIT_OK, payload
    finally:
        client.close()


def cmd_new_draft(args, cfg, logger):
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    request_id = args.request_id or str(uuid.uuid4())
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", request_id):
        raise UsageError("--request-id 只能包含 A-Za-z0-9_-，长度 1–128。", "invalid_argument")
    call_args = {"kind": args.kind, "requestId": request_id}
    if args.kind == "editor" and args.name:
        call_args["name"] = args.name
    if getattr(args, "host_conversation_id", None):
        call_args["hostConversationId"] = args.host_conversation_id
    client = HubMcpClient(cfg, install, hub, logger, tag="new-draft")
    try:
        client.start()
        res = client.call_tool("create_project", call_args, timeout=120)
        sc = ensure_tool_ok(res, "create_project")
        return EXIT_OK, {"result": sc, "request": call_args,
                         "warnings": ["create_project 会在用户剪映草稿库中新建真实项目（本次未做冒烟，避免留下测试草稿）；kind=hub 后续需浏览器/豆包画布链路。"],
                         "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
    finally:
        client.close()


def cmd_mcp_call(args, cfg, logger):
    tool = args.tool
    if not tool:
        raise UsageError("--tool 必填。", "invalid_argument")
    raw_args = args.arguments or "{}"
    if raw_args.startswith("@"):
        p = Path(raw_args[1:])
        if not p.is_file():
            raise UsageError(f"参数文件不存在：{p}", "input_not_found")
        raw_args = p.read_text(encoding="utf-8-sig")
    try:
        call_args = json.loads(raw_args)
    except Exception as exc:  # noqa: BLE001
        raise UsageError(f"--args 不是合法 JSON：{exc}", "invalid_argument")
    if not isinstance(call_args, dict):
        raise UsageError("--args 必须是 JSON 对象。", "invalid_argument")
    if tool not in READ_ONLY_MCP_TOOLS and not getattr(args, "confirm", False):
        raise UsageError(f"工具 {tool} 可能修改剪映/草稿/发起任务，必须显式传 --confirm。", "confirmation_required")
    install = detect_install(cfg, logger)
    hub = detect_hub(cfg, install, logger)
    client = HubMcpClient(cfg, install, hub, logger, tag="mcp-call")
    try:
        client.start()
        res = client.call_tool(tool, call_args, timeout=float(getattr(args, "call_timeout", None) or 180))
        payload = {"tool": tool, "arguments": call_args, "isError": res.get("isError"),
                   "result": res.get("structured") if res.get("structured") is not None else res.get("content"),
                   "raw": res.get("raw") if res.get("isError") or res.get("rpcError") else None,
                   "serverInfo": client.server_info, "transcript": str(client.transcript_path)}
        return (EXIT_OK if res.get("ok") else EXIT_BLOCKED), payload
    finally:
        client.close()


def cmd_draft_backup(args, cfg, logger):
    source, entry = resolve_draft_source(cfg, args.source)
    backup_root = Path(args.backup_root) if args.backup_root else cfg.backup_root
    info = backup_draft_dir(source, backup_root, "手动备份", logger)
    return EXIT_OK, {"backup": info, "draft": entry}


def cmd_draft_copy(args, cfg, logger):
    source, entry = resolve_draft_source(cfg, args.source)
    copy_root = Path(args.copy_root) if args.copy_root else cfg.copy_root
    copy_root.mkdir(parents=True, exist_ok=True)
    name = safe_name(args.name or source.name, "draft")
    dest = copy_root / f"{name}-{local_stamp()}"
    suffix = 1
    while dest.exists():
        dest = copy_root / f"{name}-{local_stamp()}-{suffix}"
        suffix += 1
    shutil.copytree(source, dest, copy_function=shutil.copy2)
    rows = dir_manifest(dest)
    meta = {"schema": "jy-draft-copy.v1", "source": str(source), "copy": str(dest), "createdAt": utc_now(),
            "fileCount": len(rows), "bytes": sum(r["size"] for r in rows), "files": rows}
    meta_path = dest / "_jy_copy_manifest.json"
    meta_path.write_text(json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8")
    logger.info("draft_copied", source=str(source), copy=str(dest), files=len(rows))
    return EXIT_OK, {"source": str(source), "copyDir": str(dest), "manifest": str(meta_path),
                     "fileCount": len(rows), "bytes": meta["bytes"], "draft": entry,
                     "warnings": ["副本仅供安全试验/归档，剪映不会把它当作已注册项目直接打开（加密草稿也不能手改后直接使用）。"]}


def cmd_draft_restore(args, cfg, logger):
    if not getattr(args, "confirm", False):
        raise UsageError("draft_restore 会覆盖/删除目标草稿目录中备份之后产生的文件，必须显式传 --confirm。", "confirmation_required")
    backup_root = Path(args.backup_root) if args.backup_root else cfg.backup_root
    report = restore_draft_dir(Path(args.backup), backup_root, logger, make_safety=not getattr(args, "no_safety_snapshot", False))
    return (EXIT_OK if report.get("ok") else EXIT_ERROR), {"restore": report}


def cmd_draft_wrapper(args, cfg, logger, subcommand):
    install = detect_install(cfg, logger)
    extra = {}
    if subcommand == "apply-patch":
        if not getattr(args, "confirm", False):
            raise UsageError("draft_apply 会修改草稿（即使目标是副本），必须显式传 --confirm。", "confirmation_required")
        if not getattr(args, "project_id", None):
            raise UsageError("draft_apply 需要 --project-id（剪映宿主用它定位工程）。", "invalid_argument")
        if not getattr(args, "draft", None):
            raise UsageError("draft_apply 只允许对副本操作：必须用 --draft 指定由 draft_copy 生成的副本目录。", "copy_only")
        draft_path = Path(args.draft).resolve()
        copy_root = cfg.copy_root.resolve()
        try:
            draft_path.relative_to(copy_root)
        except ValueError:
            raise UsageError(f"--draft 必须是 draft_copy 副本（位于 {copy_root} 下），拒绝对用户原草稿或任意目录执行 apply。", "copy_only")
        if not draft_path.is_dir():
            raise UsageError(f"--draft 目录不存在：{draft_path}", "draft_not_found")
        backup_root = Path(args.backup_root) if args.backup_root else cfg.backup_root
        backup = backup_draft_dir(draft_path, backup_root / "pre-apply", "draft_apply 前备份副本", logger)
        extra["backup"] = backup
        extra["draftCopy"] = str(draft_path)
    rc, payload = run_agent_cli(cfg, install, subcommand, args, logger)
    payload.update(extra)
    return rc, payload


# ---------------------------------------------------------------------------
# argparse
# ---------------------------------------------------------------------------

def add_common(parser):
    parser.add_argument("--log-dir", default=argparse.SUPPRESS, help="日志目录（默认 env JY_LOG_DIR 或 tools/apps/jianying/.jy-logs）")
    parser.add_argument("--smoke-dir", default=argparse.SUPPRESS, help="工作/备份/副本根目录（默认 env JY_SMOKE_DIR 或 _plugin_build/smoke/jianying）")
    parser.add_argument("--state-dir", "--hub-state-dir", dest="state_dir", default=argparse.SUPPRESS,
                        help="Hub MCP 独立状态目录（HUB_MCP_SHARED_STATE；默认 tools/apps/jianying/.jy-hub-state）")
    parser.add_argument("--runtime-dir", "--runtime-build", dest="runtime_dir", default=argparse.SUPPRESS,
                        help="指定 Hub MCP build 目录（含 server.mjs）或其上级目录；默认自动选择最新 MCP_VERSION")
    parser.add_argument("--install-dir", default=argparse.SUPPRESS, help="剪映安装根目录（默认 %LOCALAPPDATA%\\JianyingPro\\Apps，或环境变量 JY_INSTALL_DIR）")
    parser.add_argument("--app", default=argparse.SUPPRESS, help="指定 JianyingPro.exe 完整路径")
    parser.add_argument("--node", default=argparse.SUPPRESS, help="指定 node.exe（默认剪映自带 Node）")
    parser.add_argument("--cli", default=argparse.SUPPRESS, help="指定 jianying-agent-cli.exe")
    parser.add_argument("--call-timeout", type=float, default=argparse.SUPPRESS, help="Hub MCP 单次调用超时秒数")
    parser.add_argument("--result-out", default=argparse.SUPPRESS, help="把最终 JSON 结果另存为 UTF-8 文件")


def build_parser():
    common = argparse.ArgumentParser(add_help=False)
    add_common(common)
    parser = argparse.ArgumentParser(
        prog="jy.py", parents=[common],
        description="剪映专业版 12.1 本地适配器（jianying-agent-cli + JianyingHubMCP）",
        epilog="stdout 最后一行恒为单个 JSON；失败非零退出。")
    parser.add_argument("--version", action="version", version=f"jy.py {ADAPTER_VERSION}")
    sub = parser.add_subparsers(dest="command", required=True)

    def add(name, **kw):
        return sub.add_parser(name, parents=[common], **kw)

    p = add("probe", help="只读探测剪映/草稿/CLI/Hub MCP 状态")
    p.add_argument("--probe-mcp", action="store_true", help="额外启动独立 Hub MCP 做 tools/list 探测")

    p = add("drafts", aliases=["list_projects", "projects"], help="通过 Hub MCP list_projects 列出剪映 PC 项目")
    p.add_argument("--query")
    p.add_argument("--kind", choices=["editor", "hub"])
    p.add_argument("--page-size", type=int)
    p.add_argument("--cursor")

    p = add("state", help="通过 Hub MCP 查询剪映状态（会按需启动剪映）")
    p.add_argument("--kind", choices=["editor", "hub"], default="editor")

    p = add("open_project", help="通过 Hub MCP 打开 editor 草稿（默认先备份，需 --confirm）")
    p.add_argument("--project-id", required=True)
    p.add_argument("--confirm", action="store_true")
    p.add_argument("--no-backup", action="store_true")
    p.add_argument("--backup-root")
    p.add_argument("--ready-timeout", type=float, default=120)

    p = add("export", aliases=["render", "launch_export"], help="通过 Hub MCP 原生导出 editor 草稿为 MP4/MOV 并 ffprobe 验证")
    p.add_argument("--project-id", required=True)
    p.add_argument("--title", help="导出标题（不带扩展名；默认 jianying-export-<时间>）")
    p.add_argument("--output-dir", "--directory", dest="output_dir", required=True)
    p.add_argument("--resolution", choices=["original", "480P", "720P", "1080P", "2K", "4K", "8K"])
    p.add_argument("--format", choices=["MP4", "MOV"], default="MP4")
    p.add_argument("--frame-rate", type=float, choices=[23.976, 23.98, 24, 25, 29.97, 30, 50, 59.94, 60, 120])
    p.add_argument("--request-id", help="幂等请求号；重试原导出时请复用")
    p.add_argument("--open", action="store_true", help="工程未打开时先备份并打开（launch_export 默认开启）")
    p.add_argument("--no-open", action="store_true", help="仅对 launch_export：禁用自动打开")
    p.add_argument("--confirm", action="store_true", help="确认这是用户明确要求的真实导出")
    p.add_argument("--no-backup", action="store_true", help="--open 前不备份（不推荐）")
    p.add_argument("--backup-root")
    p.add_argument("--ready-timeout", type=float, default=120)
    p.add_argument("--export-timeout", type=float, default=900)

    p = add("new_draft", help="通过 Hub MCP create_project 新建空白草稿（会写入用户草稿库；未冒烟）")
    p.add_argument("--kind", choices=["editor", "hub"], default="editor")
    p.add_argument("--name", help="仅 kind=editor 可用")
    p.add_argument("--request-id")
    p.add_argument("--host-conversation-id")

    p = add("mcp_call", help="通用 Hub MCP tools/call 透传（只读工具白名单；其他需 --confirm）")
    p.add_argument("--tool", required=True)
    p.add_argument("--args", "-Args", dest="arguments", default="{}", help="JSON 字符串或 @文件路径")
    p.add_argument("--confirm", action="store_true")

    for name, help_text in [("draft_query", "封装 jianying-agent-cli draft query-content"),
                            ("draft_plan", "封装 jianying-agent-cli draft plan-patch"),
                            ("draft_validate", "封装 jianying-agent-cli draft validate-patch（附本地结构 lint）"),
                            ("draft_apply", "封装 jianying-agent-cli draft apply-patch（仅副本；先备份；需 --confirm）")]:
        p = add(name, help=help_text)
        p.add_argument("--input", "-Input", "-in", dest="input", required=True, help="输入 JSON 文件路径，或直接传内联 JSON")
        p.add_argument("--output", "-Output", "-out", dest="output", help="可选：CLI --output JSON 路径")
        p.add_argument("--project-id", help="传给 CLI 的 --project-id")
        p.add_argument("--draft", help="仅 draft_apply：draft_copy 生成的副本目录（必须在 --smoke-dir/drafts 下）")
        p.add_argument("--backup-root")
        p.add_argument("--confirm", action="store_true")
        p.add_argument("--cli-timeout", type=float, default=120)

    p = add("draft_copy", help="复制草稿到 <smoke-dir>/drafts（只读源 + 写副本）")
    p.add_argument("--source", required=True, help="草稿名、projectId 或草稿目录路径")
    p.add_argument("--name", help="副本名称前缀")
    p.add_argument("--copy-root")

    p = add("draft_backup", help="整目录备份草稿并生成 SHA-256 清单")
    p.add_argument("--source", required=True, help="草稿名、projectId 或草稿目录路径")
    p.add_argument("--backup-root")

    p = add("draft_restore", help="关闭剪映后按备份恢复草稿目录到逐字节一致（先自动保存当前状态安全快照）")
    p.add_argument("--backup", required=True, help="draft_backup / export --open 生成的备份目录")
    p.add_argument("--backup-root")
    p.add_argument("--confirm", action="store_true")
    p.add_argument("--no-safety-snapshot", action="store_true", help="不保存恢复前的当前状态安全快照（不建议）")
    return parser


def dispatch(args, cfg, logger):
    cmd = args.command
    if cmd == "probe":
        return cmd_probe(args, cfg, logger)
    if cmd in ("drafts", "list_projects", "projects"):
        return cmd_list_projects(args, cfg, logger)
    if cmd == "state":
        return cmd_state(args, cfg, logger)
    if cmd == "open_project":
        return cmd_open_project(args, cfg, logger)
    if cmd in ("export", "render", "launch_export"):
        return cmd_export(args, cfg, logger)
    if cmd == "new_draft":
        return cmd_new_draft(args, cfg, logger)
    if cmd == "mcp_call":
        return cmd_mcp_call(args, cfg, logger)
    if cmd == "draft_query":
        return cmd_draft_wrapper(args, cfg, logger, "query-content")
    if cmd == "draft_plan":
        return cmd_draft_wrapper(args, cfg, logger, "plan-patch")
    if cmd == "draft_validate":
        return cmd_draft_wrapper(args, cfg, logger, "validate-patch")
    if cmd == "draft_apply":
        return cmd_draft_wrapper(args, cfg, logger, "apply-patch")
    if cmd == "draft_copy":
        return cmd_draft_copy(args, cfg, logger)
    if cmd == "draft_backup":
        return cmd_draft_backup(args, cfg, logger)
    if cmd == "draft_restore":
        return cmd_draft_restore(args, cfg, logger)
    raise UsageError(f"未知命令：{cmd}")


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    cfg = Config(args)
    logger = RunLogger(cfg.log_dir, args.command)
    rc, payload = EXIT_ERROR, {}
    try:
        rc, payload = dispatch(args, cfg, logger)
    except UsageError as exc:
        rc, payload = EXIT_USAGE, {"error": {"code": exc.code, "message": str(exc)}}
    except BlockedError as exc:
        rc, payload = EXIT_BLOCKED, {"error": {"code": exc.code, "message": exc.message, **exc.extra}}
    except McpToolError as exc:
        rc, payload = EXIT_BLOCKED, {"error": {"code": exc.code, "message": exc.message}, **exc.payload}
    except KeyboardInterrupt:
        rc, payload = EXIT_ERROR, {"error": {"code": "interrupted", "message": "用户中断"}}
    except Exception as exc:  # noqa: BLE001
        rc, payload = EXIT_ERROR, {"error": {"code": type(exc).__name__, "message": str(exc)}}
        logger.info("unhandled_error", error=f"{type(exc).__name__}: {exc}")
    result = {"ok": rc == EXIT_OK, "command": args.command, "adapterVersion": ADAPTER_VERSION,
              "timestamp": utc_now(), "logPath": str(logger.path)}
    result.update(payload)
    if getattr(args, "result_out", None):
        try:
            out = Path(args.result_out)
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
            result["resultFile"] = str(out)
        except Exception as exc:  # noqa: BLE001
            result.setdefault("warnings", []).append(f"结果文件写入失败：{exc}")
    logger.info("finish", ok=rc == EXIT_OK, exitCode=rc)
    emit(result)
    logger.close()
    return rc


if __name__ == "__main__":
    sys.exit(main())

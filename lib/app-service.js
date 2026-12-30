// External creative-app adapters. Each adapter is a standalone CLI under
// tools/apps/<app>/ ; this service maps the agent-facing "action + params"
// contract onto those CLIs and serializes heavy GPU work through the shared GpuLock.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const PWSH_TIMEOUT_PARAMS = new Set(['timeout_seconds', 'start_timeout_seconds', 'lock_wait_seconds', 'gpu_lock_wait_seconds']);
const PARAM_RENAMES = {
  timeout_seconds: 'TimeoutSec',
  start_timeout_seconds: 'StartTimeoutSec',
  lock_wait_seconds: 'LockWaitSec',
  gpu_lock_wait_seconds: 'GpuLockWaitSec',
};

function pascal(key) {
  return String(key).split(/[_-]+/).filter(Boolean).map((part) => part.charAt(0).toUpperCase() + part.slice(1)).join('');
}

function kebab(key) {
  return String(key).replace(/_/g, '-');
}

function parseJsonLastLine(stdout) {
  const lines = String(stdout || '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const line = lines[i];
    if (!line.startsWith('{') && !line.startsWith('[')) continue;
    try { return JSON.parse(line); } catch { /* try earlier line */ }
  }
  try { return JSON.parse(String(stdout || '').trim()); } catch { return null; }
}

function tail(text, max = 2000) {
  const s = String(text || '').trim();
  return s.length > max ? s.slice(-max) : s;
}

const definitions = [
  {
    id: 'ae', tool: 'ae_run', title: 'After Effects 2026',
    description: 'After Effects 2026 适配器（ExtendScript JSX + aerender）。actions: probe；run_script（script=jsx 路径，json_args 对象 → 脚本可读到的 DSH/环境参数；执行后自动保存结果）；render（project=aep 路径，comp=可选合成名，output=mp4 路径，output_module=可选输出模块模板，settings 或 settings_file）；templates（列出可用渲染模板）。',
    actions: ['probe', 'run_script', 'render', 'templates'],
    kind: 'pwsh', script: 'tools/apps/adobe/ae/ae.ps1',
    jsonArgParam: 'JsonArgsFile', jsonArgKey: 'json_args',
    heavy: ['run_script', 'render'],
    paramsHint: 'script, json_args, project, comp, output, output_module, settings, settings_file, timeout_seconds, no_gpu_lock(switch), lock_wait_seconds',
  },
  {
    id: 'ps', tool: 'ps_run', title: 'Photoshop 2026',
    description: 'Photoshop 2026 适配器（COM + ExtendScript JSX）。actions: probe；run_script（script=jsx 路径，json_args 对象）；render_psd（psd=psd 路径，output=png/jpg 路径，settings/settings_file 可选）。',
    actions: ['probe', 'run_script', 'render_psd'],
    kind: 'pwsh', script: 'tools/apps/adobe/ps/ps.ps1',
    jsonArgParam: 'JsonArgsFile', jsonArgKey: 'json_args',
    heavy: ['run_script', 'render_psd'],
    paramsHint: 'script, json_args, psd, output, settings, settings_file, timeout_seconds, attach(switch), no_gpu_lock(switch), lock_wait_seconds',
  },
  {
    id: 'premiere', tool: 'premiere_run', title: 'Premiere Pro 2026',
    description: 'Premiere Pro 2026 适配器（隐藏 CEP 桥 + ExtendScript）。actions: probe；start/status/stop（启动/状态/退出）；install_bridge；run_script（script=jsx 路径，json_args 对象→__DSH_ARGS__）；smoke_edit（自动建工程/导入/1080p25 时间线/硬切/导出，output=mp4，clips 分号分隔，input_dir，clip_count，preset，force 等）；render（project=prproj，sequence=序列名，output=mp4，force 等）。',
    actions: ['probe', 'install_bridge', 'uninstall_bridge', 'start', 'stop', 'status', 'run_script', 'smoke_edit', 'render', 'help'],
    kind: 'pwsh', script: 'tools/apps/premiere/pr.ps1',
    jsonArgParam: 'JsonArgs', jsonArgKey: 'json_args', jsonArgString: true,
    heavy: ['run_script', 'smoke_edit', 'render'],
    paramsHint: 'script, json_args, output, project, project_path, sequence, clips, input_dir, clip_count, preset, seq_preset, force(switch), allow_close_other(switch), keep_open(switch), close_app(switch), no_export(switch), no_launch(switch), no_install(switch), start_timeout_seconds, timeout_seconds',
  },
  {
    id: 'blender', tool: 'blender_run', title: 'Blender 5.0',
    description: 'Blender 5.0 无头适配器。actions: probe；run_script（script=py 路径，args_json 对象→环境变量 DSH_APP_ARGS_JSON/文件；可选 blend 文件）；render_scene（blend=.blend，output=mp4/png/目录，frame 或 start_frame/end_frame，fps，resolution="1280x720"，engine=CYCLES|BLENDER_EEVEE_NEXT|BLENDER_WORKBENCH，samples，keep_frames，timeout_seconds）。',
    actions: ['probe', 'run_script', 'render_scene', 'help'],
    kind: 'pwsh', script: 'tools/apps/blender/blender.ps1',
    jsonArgParam: 'ArgsFile', jsonArgKey: 'args_json',
    heavy: ['run_script', 'render_scene'],
    paramsHint: 'script, args_json/args_file, blend, output, frame, start_frame, end_frame, fps, resolution, engine, samples, keep_frames(switch), timeout_seconds, no_lock(switch)',
  },
  {
    id: 'ue', tool: 'ue_run', title: 'Unreal Engine 5.9',
    description: 'Unreal Engine 5.9 适配器（UnrealEditor-Cmd + Python / Movie Render Queue）。actions: probe（project 可选）；run_script（project=.uproject，script=py 路径，args_json/args_file，editor_mode，null_rhi，gpu_lock，timeout_seconds）；render_mrq（project=.uproject，map=/Game/Maps/X，sequence=/Game/Sequences/Y，output=mp4 或帧目录，resolution="1280x720"，fps，start_frame，end_frame，frames_dir，keep_frames，timeout_seconds）。',
    actions: ['probe', 'run_script', 'render_mrq', 'help'],
    kind: 'pwsh', script: 'tools/apps/ue/ue.ps1',
    jsonArgParam: 'ArgsFile', jsonArgKey: 'args_json',
    heavy: ['run_script', 'render_mrq'],
    paramsHint: 'project, script, args_json/args_file, editor_mode(switch), null_rhi(switch), gpu_lock(switch), map, sequence, output, resolution, fps, start_frame, end_frame, frames_dir, keep_frames(switch), timeout_seconds',
  },
  {
    id: 'c4d', tool: 'c4d_run', title: 'Cinema 4D 2025',
    description: 'Cinema 4D 2025 适配器（c4dpy / Commandline）。actions: probe；run_script（script=py 路径，args_json）；render_scene（scene 或 project，output=mp4/png/frames 目录，frame 或 start_frame/end_frame，fps，resolution，keep_frames，timeout_seconds）。license_model 默认 MAXONAPP（2025.3.0 实测可用；传给 c4dpy 的 g_licenseModel），可传 MAXONACCOUNT|LICENSESERVER|RLM 或 NONE/PROMPT 关闭默认值。',
    actions: ['probe', 'run_script', 'render_scene', 'help'],
    kind: 'pwsh', script: 'tools/apps/c4d/c4d.ps1',
    jsonArgParam: 'ArgsFile', jsonArgKey: 'args_json',
    heavy: ['run_script', 'render_scene'],
    paramsHint: 'script, args_json, scene, output, frame, start_frame, end_frame, fps, resolution, keep_frames(switch), license_model, timeout_seconds, no_lock(switch)',
  },
  {
    id: 'jianying', tool: 'jianying_run', title: '剪映专业版 12.1',
    description: '剪映专业版 12.1 适配器（JianyingHubMCP 原生导出为主，CUA 兜底；draft_* 受宿主令牌限制会如实返回 blocked）。actions: probe(--probe_mcp)；drafts(query 可选，会按需启动剪映)；state；open_project(project_id, confirm, no_backup)；export/render/launch_export(project_id, output_dir, confirm, open, title, resolution="720P/P1080P"…, format MP4|MOV)；new_draft(name)；mcp_call(tool, args, confirm)；draft_backup/draft_copy/draft_restore/draft_query/draft_plan/draft_validate/draft_apply。',
    actions: ['probe', 'drafts', 'list_projects', 'projects', 'state', 'open_project', 'export', 'render', 'launch_export', 'new_draft', 'mcp_call', 'draft_query', 'draft_plan', 'draft_validate', 'draft_apply', 'draft_copy', 'draft_backup', 'draft_restore'],
    kind: 'python', script: 'tools/apps/jianying/jy.py',
    heavy: ['open_project', 'export', 'render', 'launch_export', 'new_draft', 'mcp_call'],
    globalFlags: ['log_dir', 'smoke_dir', 'state_dir', 'runtime_dir', 'install_dir', 'app', 'node', 'cli', 'call_timeout', 'result_out'],
    paramsHint: 'project_id, output_dir, confirm(flag), open(flag), title, resolution, format, no_backup(flag), query, probe_mcp(flag), tool, args(json), draft, source, backup, name, kind, input, script… 其余见 tools/apps/jianying/README.md',
  },
];

export const APP_DEFINITIONS = Object.freeze(Object.fromEntries(definitions.map((d) => [d.id, d])));

export class AppService {
  constructor({ pluginDir, pythonExe, gpuLock = null, logger = null, config = {} }) {
    this.pluginDir = path.resolve(pluginDir);
    this.pythonExe = pythonExe || process.env.DSH_PYTHON || 'python';
    this.gpuLock = gpuLock;
    this.logger = logger;
    this.config = config;
    this.tmpDir = path.join(os.tmpdir(), 'dsh-video-production');
  }

  log(level, message) {
    try {
      const fn = this.logger && typeof this.logger[level] === 'function' ? this.logger[level].bind(this.logger) : null;
      if (fn) fn(`[apps] ${message}`);
    } catch { /* ignore */ }
  }

  catalog() {
    return definitions.map((d) => ({ id: d.id, tool: d.tool, title: d.title, actions: d.actions, params: d.paramsHint }));
  }

  _writeTempJson(prefix, obj) {
    fs.mkdirSync(this.tmpDir, { recursive: true });
    const file = path.join(this.tmpDir, `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.json`);
    fs.writeFileSync(file, JSON.stringify(obj ?? {}, null, 2), 'utf8');
    return file;
  }

  _buildPwshArgs(def, action, params) {
    const args = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(this.pluginDir, def.script), '-Action', action];
    const tempFiles = [];
    for (const [key, value] of Object.entries(params || {})) {
      if (value === undefined || value === null) continue;
      if (key === def.jsonArgKey) {
        if (typeof value === 'string') {
          args.push(`-${def.jsonArgParam}`, value);
        } else if (def.jsonArgString) {
          args.push(`-${def.jsonArgParam}`, JSON.stringify(value));
        } else {
          const file = this._writeTempJson(`${def.id}-args`, value);
          tempFiles.push(file);
          args.push(`-${def.jsonArgParam}`, file);
        }
        continue;
      }
      if (key === 'args_file' || key === 'json_args_file' || key === 'settings_file' || key === 'script') {
        args.push(`-${PARAM_RENAMES[key] ?? pascal(key)}`, String(value));
        continue;
      }
      if (typeof value === 'boolean') {
        if (value) args.push(`-${PARAM_RENAMES[key] ?? pascal(key)}`);
        continue;
      }
      if (Array.isArray(value)) {
        args.push(`-${PARAM_RENAMES[key] ?? pascal(key)}`, value.join(';'));
        continue;
      }
      args.push(`-${PARAM_RENAMES[key] ?? pascal(key)}`, String(value));
    }
    return { args, tempFiles };
  }

  _buildPythonArgs(def, action, params) {
    const globals = [];
    const local = [];
    for (const [key, value] of Object.entries(params || {})) {
      if (value === undefined || value === null) continue;
      const isGlobal = Array.isArray(def.globalFlags) && def.globalFlags.includes(key);
      const target = isGlobal ? globals : local;
      const flag = `--${kebab(key)}`;
      if (typeof value === 'boolean') {
        if (value) target.push(flag);
      } else if (typeof value === 'object') {
        target.push(flag, JSON.stringify(value));
      } else {
        target.push(flag, String(value));
      }
    }
    return [path.join(this.pluginDir, def.script), ...globals, action, ...local];
  }

  _run(exe, args, { timeoutMs = 1800000, cwd, env } = {}) {
    return new Promise((resolve) => {
      let stdout = '';
      let stderr = '';
      let timedOut = false;
      const child = spawn(exe, args, { cwd: cwd || this.pluginDir, windowsHide: true, env: env || process.env });
      const timer = setTimeout(() => {
        timedOut = true;
        try { child.kill(); } catch { /* ignore */ }
      }, timeoutMs);
      child.stdout?.on('data', (d) => { stdout += d.toString(); });
      child.stderr?.on('data', (d) => { stderr += d.toString(); });
      child.on('error', (error) => {
        clearTimeout(timer);
        resolve({ code: -1, stdout, stderr: `${stderr}\n${error.message}`, timedOut });
      });
      child.on('close', (code) => {
        clearTimeout(timer);
        resolve({ code: code ?? -1, stdout, stderr, timedOut });
      });
    });
  }

  async run(app, action, params = {}) {
    const def = APP_DEFINITIONS[app];
    if (!def) throw new Error(`未知 app "${app}"`);
    const act = String(action || '').trim();
    if (!def.actions.includes(act)) throw new Error(`app ${app} 不支持 action "${action}"（可用：${def.actions.join(', ')}）`);
    if (!fs.existsSync(path.join(this.pluginDir, def.script))) {
      return { ok: false, app, action: act, error: `适配器脚本尚未就绪：缺少 ${def.script}` };
    }
    if (params !== undefined && (typeof params !== 'object' || Array.isArray(params) || params === null)) {
      throw new Error('params 必须是对象');
    }
    let p = { ...(params || {}) };
    const heavy = def.heavy.includes(act);
    let locked = false;
    const lockLabel = `app:${app}:${act}`;
    if (heavy && this.gpuLock) {
      await this.gpuLock.acquire(lockLabel, { waitMs: 1800000 });
      locked = true;
    }
    if (locked) {
      // The plugin-level lock is already held; tell CLI adapters not to take
      // their own dev lock (different files/paths) for this call.
      if (def.id === 'ae' || def.id === 'ps') p.no_gpu_lock = true;
      if (def.id === 'blender' || def.id === 'ue' || def.id === 'c4d') p.no_lock = true;
    }
    let tempFiles = [];
    try {
      const exe = def.kind === 'python' ? this.pythonExe : 'powershell.exe';
      let args;
      if (def.kind === 'python') {
        args = this._buildPythonArgs(def, act, p);
      } else {
        const built = this._buildPwshArgs(def, act, p);
        args = built.args;
        tempFiles = built.tempFiles;
      }
      const timeoutMs = Number(p.timeout_seconds) > 0 ? Math.min(3600000, Number(p.timeout_seconds) * 1000 + 120000) : 1800000;
      this.log('info', `${app}.${act} 开始：${exe} ${args.filter((a) => !String(a).startsWith('--') && !String(a).startsWith('-')).slice(0, 3).join(' ')}…`);
      const childEnv = {
        ...process.env,
        DSH_GPU_LOCK_SCRIPT: path.join(this.pluginDir, 'tools', 'gpu_lock.py'),
        DSH_GPU_LOCK_PYTHON: this.pythonExe,
        ...(this.gpuLock?.dir ? { DSH_GPU_LOCK_DIR: this.gpuLock.dir, VIDEO_GPU_LOCK: this.gpuLock.dir } : {}),
        ...(locked ? { DSH_GPU_LOCK_HELD: '1' } : {}),
      };
      const result = await this._run(exe, args, { timeoutMs, env: childEnv });
      const parsed = parseJsonLastLine(result.stdout);
      const ok = result.code === 0 && parsed && parsed.ok !== false;
      const out = {
        ok: Boolean(ok),
        app,
        action: act,
        exit_code: result.code,
        timed_out: result.timedOut,
        result: parsed ?? null,
      };
      if (!ok) {
        out.error = parsed?.error || parsed?.message || (result.timedOut ? `超时（${Math.round(timeoutMs / 1000)} 秒）` : `CLI 退出码 ${result.code}`);
        out.stderr_tail = tail(result.stderr, 1200);
        if (!parsed) out.stdout_tail = tail(result.stdout, 1200);
      }
      this.log(ok ? 'info' : 'warn', `${app}.${act} ${ok ? '完成' : '失败'}${parsed?.logPath ? `（日志 ${parsed.logPath}）` : ''}`);
      return out;
    } finally {
      for (const file of tempFiles) {
        try { fs.rmSync(file, { force: true }); } catch { /* ignore */ }
      }
      if (locked) this.gpuLock.release(lockLabel);
    }
  }
}

// ComfyUI video generation client for the local DeepSeek Harness plugin.
// Uses only Node.js built-ins so the bundle can be linked into a DSH profile without dependencies.

import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { randomBytes, randomInt, randomUUID } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { MODEL_CATALOG, MODEL_PRIORITY, LTX_AUDIO_VERIFIED_FRAMES } from './model-catalog.js';
import { defaultComfyDir, defaultPythonExe, defaultOutputDir, normalizeExecutable } from './paths.js';

export { MODEL_CATALOG, MODEL_PRIORITY };

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(HERE, '..');
const DEFAULT_TEMPLATE = path.join(PLUGIN_DIR, 'workflows', 'ltx25_t2v.json');

const DEFAULT_NEGATIVE = 'blurry, low quality, distorted, static, watermark, text, cartoon';
const DEFAULT_WAIT_SECONDS = 30;
const MAX_WAIT_SECONDS = 120;
// Kept as an alias for the original LTX-only API.
export const PRESETS = MODEL_CATALOG.ltx25.presets;

export const DEFAULT_CONFIG = Object.freeze({
  comfyDir: defaultComfyDir(),
  pythonExe: defaultPythonExe(),
  host: '127.0.0.1',
  port: 8188,
  outputDir: defaultOutputDir(),
  autoStart: true,
  autoDownload: true,
  enableManager: true,
  startTimeoutMs: 240000,
});

export function normalizeConfig(raw = {}) {
  const merged = { ...DEFAULT_CONFIG, ...(raw && typeof raw === 'object' ? raw : {}) };
  let host = String(merged.host || DEFAULT_CONFIG.host);
  if (host === '0.0.0.0' || host === '::') host = '127.0.0.1';
  const port = Number(merged.port);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`comfy-video: invalid port ${JSON.stringify(merged.port)}`);
  }
  const startTimeoutMs = Number(merged.startTimeoutMs);
  return {
    comfyDir: path.resolve(String(merged.comfyDir)),
    pythonExe: normalizeExecutable(merged.pythonExe, defaultPythonExe()),
    host,
    port,
    outputDir: path.resolve(String(merged.outputDir)),
    autoStart: merged.autoStart !== false,
    autoDownload: merged.autoDownload !== false,
    enableManager: merged.enableManager !== false,
    startTimeoutMs: Number.isFinite(startTimeoutMs) && startTimeoutMs >= 1000 ? startTimeoutMs : DEFAULT_CONFIG.startTimeoutMs,
  };
}

export function isTerminalStatus(status) {
  return status === 'completed' || status === 'failed' || status === 'cancelled';
}

function delay(ms, signal) {
  return new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    let timer = null;
    const finish = () => {
      if (timer) clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
      resolve();
    };
    const onAbort = () => finish();
    timer = setTimeout(finish, Math.max(0, ms));
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

function asNumber(value, label) {
  const number = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
  if (typeof number !== 'number' || !Number.isFinite(number)) {
    throw new Error(`${label} 必须是数字（收到 ${JSON.stringify(value)}）`);
  }
  return number;
}

function roundUpTo32(value) {
  return Math.ceil(value / 32) * 32;
}

function makeJobId(date = new Date()) {
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}-${pad(date.getHours())}${pad(date.getMinutes())}${pad(date.getSeconds())}`;
  return `cv-${stamp}-${randomBytes(2).toString('hex')}`;
}

function extractErrorMessage(text) {
  const raw = String(text ?? '');
  try {
    const data = JSON.parse(raw);
    const parts = [];
    if (data?.error) {
      const error = data.error;
      parts.push(typeof error === 'string' ? error : (error.message || error.type || JSON.stringify(error)));
      if (error && typeof error === 'object' && error.details) parts.push(String(error.details));
    }
    for (const [nodeId, info] of Object.entries(data?.node_errors || {})) {
      for (const item of info?.errors || []) {
        parts.push(`节点 ${nodeId} (${info?.class_type || '?'}): ${item?.message || JSON.stringify(item)}${item?.details ? ` — ${item.details}` : ''}`);
      }
    }
    if (parts.length > 0) return parts.join(' | ').slice(0, 2000);
  } catch {
    // Not JSON: fall through.
  }
  return raw.replace(/\s+/g, ' ').trim().slice(0, 600);
}

function extractHistoryError(entry) {
  const messages = Array.isArray(entry?.status?.messages) ? entry.status.messages : [];
  for (const message of messages) {
    if (!Array.isArray(message) || message.length < 2) continue;
    const [kind, data] = message;
    if (kind === 'execution_error') {
      const type = data?.exception_type || 'ExecutionError';
      const text = data?.exception_message || '未知错误';
      const node = data?.node_id ? `节点 ${data.node_id}${data.node_type ? ` (${data.node_type})` : ''}: ` : '';
      return `${node}${type}: ${String(text).trim()}`.slice(0, 2000);
    }
    if (kind === 'execution_interrupted') return '任务被中断';
  }
  return 'ComfyUI 执行失败（status = error）';
}

function findVideoRefs(outputs) {
  const found = [];
  const seen = new Set();
  const visit = (value) => {
    if (Array.isArray(value)) {
      for (const item of value) visit(item);
      return;
    }
    if (value && typeof value === 'object') {
      if (typeof value.filename === 'string' && /\.(mp4|webm|mov|mkv)$/i.test(value.filename) && typeof value.type === 'string') {
        const key = `${value.type}|${value.subfolder ?? ''}|${value.filename}`;
        if (!seen.has(key)) {
          seen.add(key);
          found.push({ filename: value.filename, subfolder: value.subfolder ?? '', type: value.type });
        }
        return;
      }
      for (const child of Object.values(value)) visit(child);
    }
  };
  visit(outputs);
  return found;
}

function resolveForModel(modelId, args, common) {
  const model = MODEL_CATALOG[modelId];
  const presetName = common.presetName;
  const preset = model.presets[presetName];
  if (!preset) throw new Error(`未知 preset "${presetName}"（${modelId} 可用：${Object.keys(model.presets).join(', ')}）`);

  const fps = common.fps === undefined ? preset.fps : common.fps;
  if (!model.constraints.fps.includes(fps)) {
    throw new Error(`模型 ${modelId} 不支持 fps=${fps}（支持 ${model.constraints.fps.join('/')}）`);
  }

  const rule = model.constraints.frames;
  let frames;
  if (common.frames !== undefined) {
    frames = common.frames;
    if (frames < rule.min || frames > rule.max || (frames - rule.offset) % rule.step !== 0) {
      throw new Error(`模型 ${modelId} 的 frames 必须是 ${rule.offset}+k×${rule.step}，且在 ${rule.min}–${rule.max} 之间（例如 ${rule.min} 或 ${rule.max}）`);
    }
  } else if (common.durationSeconds !== undefined) {
    const target = common.durationSeconds * fps;
    const kMin = Math.ceil((rule.min - rule.offset) / rule.step);
    const kMax = Math.floor((rule.max - rule.offset) / rule.step);
    const k = Math.max(kMin, Math.min(kMax, Math.round((target - rule.offset) / rule.step)));
    frames = rule.offset + k * rule.step;
    const actual = frames / fps;
    if (Math.abs(actual - common.durationSeconds) > 0.5) {
      throw new Error(`模型 ${modelId} 无法贴近 ${common.durationSeconds} 秒（最近 ${actual.toFixed(2)} 秒）`);
    }
  } else {
    frames = preset.frames;
  }

  const width = common.width === undefined ? preset.width : roundUpTo32(common.width);
  const height = common.height === undefined ? preset.height : roundUpTo32(common.height);
  const limits = model.constraints;
  if (!Number.isFinite(width) || !Number.isFinite(height) || width < limits.minDim || height < limits.minDim || width > limits.maxDim || height > limits.maxDim) {
    throw new Error(`模型 ${modelId} 的 width/height 必须在 ${limits.minDim}–${limits.maxDim} 之间（会向上取整为 32 的倍数）`);
  }
  if (width * height > limits.maxPixels) {
    throw new Error(`分辨率 ${width}×${height} 超过模型 ${modelId} 的 ${limits.maxPixels} 像素上限`);
  }

  let audio;
  if (common.audio === undefined) {
    audio = modelId === 'ltx25' ? LTX_AUDIO_VERIFIED_FRAMES.has(frames) : true;
  } else {
    audio = common.audio;
  }

  return {
    prompt: common.prompt,
    negativePrompt: common.negativePrompt,
    seed: common.seed,
    outputName: common.outputName,
    waitSeconds: common.waitSeconds,
    model: modelId,
    modelTitle: model.title,
    modelRequested: 'auto',
    modelReason: '',
    preset: presetName,
    width,
    height,
    frames,
    fps,
    durationSeconds: frames / fps,
    audio,
  };
}

export function resolveGenerationSpec(args, options = {}) {
  if (!args || typeof args !== 'object' || Array.isArray(args)) throw new Error('参数必须是一个对象');
  const prompt = typeof args.prompt === 'string' ? args.prompt.trim() : '';
  if (!prompt) throw new Error('prompt 不能为空：请描述视频画面、动作、镜头和风格');
  if (prompt.length > 5000) throw new Error('prompt 过长（最多 5000 字符）');

  const presetName = args.preset === undefined ? 'standard' : String(args.preset);
  if (!Object.values(MODEL_CATALOG).some((model) => model.presets[presetName])) {
    throw new Error(`未知 preset "${presetName}"，可用：${Object.keys(MODEL_CATALOG.ltx25.presets).join(', ')}`);
  }

  if (args.frames !== undefined && args.duration_seconds !== undefined) throw new Error('frames 和 duration_seconds 只能指定一个');
  let framesValue;
  if (args.frames !== undefined) {
    framesValue = asNumber(args.frames, 'frames');
    if (!Number.isInteger(framesValue)) throw new Error('frames 必须是整数');
  }
  let requestedDuration;
  if (args.duration_seconds !== undefined) {
    requestedDuration = asNumber(args.duration_seconds, 'duration_seconds');
    if (requestedDuration < 0.3 || requestedDuration > 15.1) throw new Error('duration_seconds 必须在 0.3–15.1 秒之间');
  }
  let requestedFps;
  if (args.fps !== undefined) {
    requestedFps = asNumber(args.fps, 'fps');
    if (!Number.isInteger(requestedFps)) throw new Error('fps 必须是整数');
  }
  const requestedWidth = args.width === undefined ? undefined : asNumber(args.width, 'width');
  const requestedHeight = args.height === undefined ? undefined : asNumber(args.height, 'height');

  let seed;
  if (args.seed === undefined) seed = randomInt(0, 2147483647);
  else {
    seed = asNumber(args.seed, 'seed');
    if (!Number.isInteger(seed) || seed < 0 || seed > 2147483647) throw new Error('seed 必须是 0–2147483647 的整数');
  }

  let negativePrompt = DEFAULT_NEGATIVE;
  if (args.negative_prompt !== undefined) {
    if (typeof args.negative_prompt !== 'string') throw new Error('negative_prompt 必须是字符串');
    negativePrompt = args.negative_prompt.slice(0, 2000);
  }

  if (args.audio !== undefined && typeof args.audio !== 'boolean') throw new Error('audio 必须是布尔值 true/false');

  let outputName = null;
  if (args.output_name !== undefined) {
    if (typeof args.output_name !== 'string') throw new Error('output_name 必须是字符串');
    const trimmed = args.output_name.trim();
    if (!trimmed) throw new Error('output_name 不能为空字符串');
    if (trimmed.length > 120) throw new Error('output_name 过长（最多 120 字符）');
    if (/[\\/:*?"<>|\u0000-\u001f]/.test(trimmed)) throw new Error('output_name 只能是文件名，不能包含路径分隔符或 : * ? " < > | 等字符');
    if (trimmed === '.' || trimmed === '..') throw new Error('output_name 无效');
    outputName = trimmed.replace(/\.(mp4|webm|mov|mkv)$/i, '');
    if (!outputName) throw new Error('output_name 无效');
  }

  let waitSeconds = DEFAULT_WAIT_SECONDS;
  if (args.wait_seconds !== undefined) {
    waitSeconds = asNumber(args.wait_seconds, 'wait_seconds');
    if (waitSeconds < 0) waitSeconds = 0;
    if (waitSeconds > MAX_WAIT_SECONDS) waitSeconds = MAX_WAIT_SECONDS;
  }

  let requestedModel = 'auto';
  if (args.model !== undefined && args.model !== null && args.model !== '') {
    const raw = String(args.model).trim().toLowerCase();
    if (raw === 'auto' || raw === 'best') requestedModel = 'auto';
    else if (MODEL_CATALOG[raw]) requestedModel = raw;
    else throw new Error(`未知 model "${args.model}"，可用：auto, best, ${MODEL_PRIORITY.join(', ')}`);
  }

  const common = {
    prompt,
    negativePrompt,
    presetName,
    seed,
    audio: args.audio,
    outputName,
    waitSeconds,
    fps: requestedFps,
    frames: framesValue,
    durationSeconds: requestedDuration,
    width: requestedWidth,
    height: requestedHeight,
  };

  if (requestedModel !== 'auto') {
    const spec = resolveForModel(requestedModel, args, common);
    spec.modelRequested = requestedModel;
    spec.modelReason = `用户指定 ${requestedModel}`;
    return spec;
  }

  // "draft" and 25fps are explicit speed signals: try the fast LTX path first.
  const autoOrder = [];
  if (presetName === 'draft' || requestedFps === 25) autoOrder.push('ltx25');
  for (const id of MODEL_PRIORITY) if (!autoOrder.includes(id)) autoOrder.push(id);

  const skipped = [];
  for (const id of autoOrder) {
    try {
      const spec = resolveForModel(id, args, common);
      spec.modelRequested = 'auto';
      spec.modelReason = presetName === 'draft' || requestedFps === 25
        ? `auto：${presetName === 'draft' ? 'draft 草稿' : '25fps'} 优先快速方案，选择 ${id}`
        : skipped.length > 0
          ? `auto：画质优先选择 ${id}（${skipped.join('；')}）`
          : `auto：画质优先选择 ${id}`;
      return spec;
    } catch (error) {
      skipped.push(`${id} 不适用：${error.message}`);
    }
  }
  throw new Error(`没有模型能满足这组参数：\n- ${skipped.join('\n- ')}`);
}

export function publicPresets(modelId = 'ltx25') {
  const model = MODEL_CATALOG[modelId];
  if (!model) throw new Error(`未知 model "${modelId}"`);
  return Object.entries(model.presets).map(([name, value]) => ({
    name,
    ...value,
    duration_seconds: Math.round((value.frames / value.fps) * 100) / 100,
    audio_default: modelId === 'ltx25' ? LTX_AUDIO_VERIFIED_FRAMES.has(value.frames) : true,
  }));
}

export class ComfyVideoService {
  constructor(config = {}, logger = null) {
    this.cfg = normalizeConfig(config);
    this.logger = logger;
    this.baseUrl = `http://${this.cfg.host}:${this.cfg.port}`;
    this.jobsFile = path.join(this.cfg.outputDir, 'jobs.json');
    this.jobs = new Map();
    this.clientId = `dsh-comfy-video-${randomUUID()}`;
    this._child = null;
    this._lastSpawnError = null;
    this._launchCount = 0;
    this.logFile = path.join(path.dirname(this.cfg.comfyDir), 'logs', 'comfyui-auto.log');
    this.logsDir = path.dirname(this.logFile);
    this.downloadsFile = path.join(this.logsDir, 'comfy-video-model-downloads.json');
    this.downloads = new Map();
    this._template = null;
    this._loadPersisted();
    this._loadDownloads();
  }

  log(level, message) {
    try {
      const fn = this.logger && typeof this.logger[level] === 'function' ? this.logger[level].bind(this.logger) : null;
      if (fn) fn(`[comfy-video] ${message}`);
    } catch {
      // Logging must never fail the tool call.
    }
  }

  _loadPersisted() {
    try {
      if (!fs.existsSync(this.jobsFile)) return;
      const data = JSON.parse(fs.readFileSync(this.jobsFile, 'utf8'));
      for (const job of Array.isArray(data?.jobs) ? data.jobs : []) {
        if (job && typeof job.id === 'string' && typeof job.promptId === 'string') {
          if (!job.model) job.model = 'ltx25';
          this.jobs.set(job.id, job);
        }
      }
    } catch (error) {
      this.log('warn', `读取历史任务失败: ${error.message}`);
    }
  }

  _persist() {
    try {
      fs.mkdirSync(this.cfg.outputDir, { recursive: true });
      const jobs = [...this.jobs.values()]
        .sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
        .slice(0, 60);
      const temp = `${this.jobsFile}.tmp`;
      fs.writeFileSync(temp, JSON.stringify({ version: 1, jobs }, null, 2), 'utf8');
      fs.renameSync(temp, this.jobsFile);
    } catch (error) {
      this.log('warn', `保存任务记录失败: ${error.message}`);
    }
  }

  _loadDownloads() {
    try {
      if (!fs.existsSync(this.downloadsFile)) return;
      const data = JSON.parse(fs.readFileSync(this.downloadsFile, 'utf8'));
      for (const task of Array.isArray(data?.tasks) ? data.tasks : []) {
        if (task && typeof task.id === 'string' && typeof task.model === 'string' && typeof task.targetPath === 'string') {
          if (!task.fileName && typeof task.file === 'string') task.fileName = task.file;
          if (!task.fileName) continue;
          this.downloads.set(task.id, task);
        }
      }
    } catch (error) {
      this.log('warn', `读取模型下载状态失败: ${error.message}`);
    }
  }

  _persistDownloads() {
    try {
      fs.mkdirSync(this.logsDir, { recursive: true });
      const temp = `${this.downloadsFile}.tmp`;
      fs.writeFileSync(temp, JSON.stringify({ version: 1, tasks: [...this.downloads.values()] }, null, 2), 'utf8');
      fs.renameSync(temp, this.downloadsFile);
    } catch (error) {
      this.log('warn', `保存模型下载状态失败: ${error.message}`);
    }
  }

  _modelFileStatus(file) {
    const targetPath = path.join(this.cfg.comfyDir, 'models', file.kind, file.fileName);
    let actualBytes = null;
    try {
      const stat = fs.statSync(targetPath);
      if (stat.isFile()) actualBytes = stat.size;
    } catch {
      // Missing is fine; reported through ok=false.
    }
    return { ...file, targetPath, actualBytes, ok: actualBytes === file.bytes };
  }

  _missingModelFiles(modelId) {
    const model = MODEL_CATALOG[modelId];
    if (!model) throw new Error(`未知 model "${modelId}"`);
    return model.files.map((file) => this._modelFileStatus(file)).filter((file) => !file.ok);
  }

  modelInstalled(modelId) {
    return this._missingModelFiles(modelId).length === 0;
  }

  _sumFileBytes(dir) {
    let total = 0;
    try {
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        if (!entry.isFile()) continue;
        try {
          total += fs.statSync(path.join(dir, entry.name)).size;
        } catch {
          // A part can disappear while the script is assembling.
        }
      }
    } catch {
      // No parts directory yet.
    }
    return total;
  }

  downloadView(task) {
    let finalBytes = null;
    try {
      const stat = fs.statSync(task.targetPath);
      if (stat.isFile()) finalBytes = stat.size;
    } catch {
      // Still downloading.
    }
    const complete = finalBytes === task.totalBytes;
    const partsDir = path.join(path.dirname(task.targetPath), `.hfparts_${task.fileName}`);
    const downloaded = complete
      ? task.totalBytes
      : Math.min(this._sumFileBytes(partsDir), task.totalBytes);
    let running = false;
    if (!complete && task.pid) {
      try {
        process.kill(task.pid, 0);
        running = true;
      } catch (error) {
        running = error?.code === 'EPERM';
      }
    }
    const status = complete ? 'completed' : running ? 'downloading' : 'failed';
    const elapsedSeconds = Math.max(0, (Date.now() - Date.parse(task.startedAt)) / 1000);
    return {
      download_id: task.id,
      model: task.model,
      file: task.fileName,
      kind: task.kind,
      target_path: task.targetPath,
      status,
      bytes_total: task.totalBytes,
      bytes_downloaded: downloaded,
      percent: task.totalBytes > 0 ? Math.round((downloaded / task.totalBytes) * 1000) / 10 : null,
      elapsed_seconds: Math.round(elapsedSeconds * 10) / 10,
      avg_mb_per_second: elapsedSeconds > 1 ? Math.round((downloaded / elapsedSeconds / 1024 / 1024) * 10) / 10 : null,
      log_path: task.logPath,
      message: status === 'completed'
        ? '这个文件已下载完成。'
        : status === 'failed'
          ? '下载进程已经退出但文件尚未完整；可再次调用 comfy_video_install_model 继续（支持断点续传），或查看日志。'
          : '下载仍在后台进行。',
    };
  }

  _activeDownloadForModel(modelId) {
    for (const task of this.downloads.values()) {
      if (task.model === modelId && this.downloadView(task).status === 'downloading') return task;
    }
    return null;
  }

  _pruneCompletedDownloads() {
    let changed = false;
    for (const [id, task] of [...this.downloads]) {
      if (this.downloadView(task).status === 'completed') {
        this.downloads.delete(id);
        changed = true;
      }
    }
    if (changed) this._persistDownloads();
  }

  _startModelDownload(modelId, file) {
    const scriptPath = path.join(PLUGIN_DIR, 'tools', 'hf-fetch.ps1');
    if (!fs.existsSync(scriptPath)) throw new Error(`找不到模型下载脚本：${scriptPath}`);
    if (!file.url) throw new Error(`模型文件 ${file.fileName} 没有可用的下载地址`);
    const outDir = path.join(this.cfg.comfyDir, 'models', file.kind);
    fs.mkdirSync(outDir, { recursive: true });
    fs.mkdirSync(this.logsDir, { recursive: true });
    const id = `dl-${Date.now().toString(36)}-${randomBytes(2).toString('hex')}`;
    const logPath = path.join(this.logsDir, `model-download-${id}-${file.fileName}.log`);
    const systemRoot = process.env.SystemRoot || 'C:\\Windows';
    const powershell = path.join(systemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const exe = fs.existsSync(powershell) ? powershell : 'powershell.exe';
    const outFd = fs.openSync(logPath, 'w');
    let child;
    try {
      child = spawn(
        exe,
        [
          '-NoProfile', '-ExecutionPolicy', 'Bypass',
          '-File', scriptPath,
          '-Url', file.url,
          '-FileName', file.fileName,
          '-OutDir', outDir,
          '-Connections', '64',
          '-ChunkMB', '8',
          '-TotalBytes', String(file.bytes),
        ],
        {
          cwd: PLUGIN_DIR,
          windowsHide: true,
          stdio: ['ignore', outFd, outFd],
          env: process.env,
        },
      );
    } finally {
      fs.closeSync(outFd);
    }
    child.on('error', (error) => {
      this.log('warn', `模型下载进程启动错误: ${error.message}`);
    });
    child.unref();
    const task = {
      id,
      model: modelId,
      fileName: file.fileName,
      kind: file.kind,
      targetPath: path.join(outDir, file.fileName),
      url: file.url,
      totalBytes: file.bytes,
      startedAt: new Date().toISOString(),
      logPath,
      pid: child.pid,
    };
    this.downloads.set(id, task);
    this._persistDownloads();
    this.log('info', `开始下载模型文件 ${modelId}/${file.kind}/${file.fileName}（pid=${child.pid}）`);
    return task;
  }

  async installModel(modelId, { waitSeconds = 0, signal } = {}) {
    const id = String(modelId ?? '').trim();
    const model = MODEL_CATALOG[id];
    if (!model) throw new Error(`未知 model "${modelId}"，可用：${MODEL_PRIORITY.join(', ')}`);
    let wait = Number(waitSeconds);
    if (!Number.isFinite(wait) || wait < 0) wait = 0;
    wait = Math.min(300, wait);
    const deadline = Date.now() + wait * 1000;
    this._pruneCompletedDownloads();
    let task = this._activeDownloadForModel(id);
    for (;;) {
      const missing = this._missingModelFiles(id);
      if (missing.length === 0) {
        if (task) {
          this.downloads.delete(task.id);
          this._persistDownloads();
        }
        return { model: id, model_title: model.title, status: 'ready', installed: true, message: '模型已就绪，可以生成视频。' };
      }
      if (!model.installable) {
        throw new Error(`模型 ${id} 缺少文件且没有可用的自动下载地址：${missing.map((item) => `${item.kind}/${item.fileName}`).join(', ')}。`);
      }
      if (!task) {
        if (signal?.aborted) throw new Error('操作已取消');
        for (const [oldId, oldTask] of [...this.downloads]) {
          if (oldTask.model === id && this.downloadView(oldTask).status !== 'downloading') this.downloads.delete(oldId);
        }
        const next = missing.find((item) => item.url);
        if (!next) throw new Error(`模型 ${id} 缺失的文件没有可用的下载地址`);
        task = this._startModelDownload(id, next);
      }
      const view = this.downloadView(task);
      if (view.status === 'completed') {
        this.downloads.delete(task.id);
        this._persistDownloads();
        task = null;
        continue;
      }
      if (view.status === 'failed') {
        return {
          model: id,
          model_title: model.title,
          status: 'failed',
          installed: false,
          download: view,
          message: '下载进程已退出但文件尚未完整。再次调用 comfy_video_install_model 可继续（支持断点续传），或查看日志。',
        };
      }
      if (Date.now() >= deadline || signal?.aborted) {
        return {
          model: id,
          model_title: model.title,
          status: 'downloading',
          installed: false,
          download: view,
          message: '模型正在后台下载。继续调用 comfy_video_install_model 并传 wait_seconds 等待；下载支持断点续传。',
        };
      }
      await delay(1000, signal);
    }
  }

  catalogView({ includePresets = true } = {}) {
    this._pruneCompletedDownloads();
    const models = MODEL_PRIORITY.map((id) => {
      const model = MODEL_CATALOG[id];
      const missing = this._missingModelFiles(id);
      const out = {
        id,
        title: model.title,
        tier: model.tier,
        quality_rank: model.quality_rank,
        installed: missing.length === 0,
        installable: model.installable,
        audio: model.audio,
        summary: model.summary,
        best_for: model.best_for,
        max_duration_seconds: Math.round((model.constraints.frames.max / model.constraints.fps[0]) * 100) / 100,
        fps: model.constraints.fps,
        benchmark: model.benchmark,
        missing_files: missing.map((file) => `${file.kind}/${file.fileName}`),
        missing_bytes: missing.reduce((sum, file) => sum + Math.max(0, file.bytes - (file.actualBytes ?? 0)), 0),
      };
      if (includePresets) {
        out.presets = Object.fromEntries(Object.entries(model.presets).map(([nameKey, value]) => [
          nameKey,
          {
            width: value.width,
            height: value.height,
            frames: value.frames,
            fps: value.fps,
            duration_seconds: Math.round((value.frames / value.fps) * 100) / 100,
            description: value.description,
          },
        ]));
        out.frames_rule = `${model.constraints.frames.offset}+k×${model.constraints.frames.step}，${model.constraints.frames.min}–${model.constraints.frames.max}`;
        out.max_pixels = model.constraints.maxPixels;
      }
      const downloads = [...this.downloads.values()].filter((task) => task.model === id).map((task) => this.downloadView(task));
      if (downloads.length > 0) out.downloads = downloads;
      return out;
    });
    return {
      quality_order: MODEL_PRIORITY,
      recommended_installed: (models.find((model) => model.installed) ?? {}).id ?? null,
      selection_policy: 'auto 默认按画质优先顺序尝试；遇到 preset=draft、fps=25、约 4.5 秒以内短时长、或超出 H3 分辨率/frames 限制时自动改用 ltx25。',
      models,
      downloads: [...this.downloads.values()].map((task) => this.downloadView(task)),
    };
  }

  _requireJob(jobId) {
    const id = String(jobId ?? '').trim();
    if (!id) throw new Error('job_id 不能为空');
    const job = this.jobs.get(id);
    if (!job) throw new Error(`找不到任务 "${id}"。可以先调用 comfy_video_status 查看最近任务。`);
    return job;
  }

  async _fetch(pathname, { method = 'GET', body, timeoutMs = 15000, signal } = {}) {
    const controller = new AbortController();
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, timeoutMs);
    const onAbort = () => controller.abort();
    if (signal) {
      if (signal.aborted) controller.abort();
      else signal.addEventListener('abort', onAbort, { once: true });
    }
    try {
      const init = { method, signal: controller.signal };
      if (body !== undefined) {
        init.headers = { 'content-type': 'application/json' };
        init.body = JSON.stringify(body);
      }
      const response = await fetch(this.baseUrl + pathname, init);
      if (!response.ok) {
        let text = '';
        try {
          text = await response.text();
        } catch {
          // ignore body failure
        }
        const error = new Error(extractErrorMessage(text) || `HTTP ${response.status}`);
        error.status = response.status;
        error.body = text;
        throw error;
      }
      return response;
    } catch (error) {
      if (timedOut) throw new Error(`请求 ComfyUI 超时（${timeoutMs}ms）：${pathname}`);
      if (error?.name === 'AbortError' && signal?.aborted) throw new Error('操作已取消');
      throw error;
    } finally {
      clearTimeout(timer);
      if (signal) signal.removeEventListener('abort', onAbort);
    }
  }

  async _json(pathname, options = {}) {
    const response = await this._fetch(pathname, options);
    return await response.json();
  }

  async _buffer(pathname, options = {}) {
    const response = await this._fetch(pathname, options);
    return Buffer.from(await response.arrayBuffer());
  }

  async serverHealth({ timeoutMs = 1500, signal } = {}) {
    try {
      const data = await this._json('/system_stats', { timeoutMs, signal });
      const device = Array.isArray(data?.devices) ? data.devices[0] : null;
      return {
        running: true,
        url: this.baseUrl,
        version: data?.system?.comfyui_version ?? null,
        device: device?.name ?? null,
        vram_total_mb: Number.isFinite(device?.vram_total) ? Math.round(device.vram_total / 1024 / 1024) : null,
        vram_free_mb: Number.isFinite(device?.vram_free) ? Math.round(device.vram_free / 1024 / 1024) : null,
      };
    } catch (error) {
      return { running: false, url: this.baseUrl, error: error.message };
    }
  }

  _tailLog(maxChars = 1600) {
    try {
      const stat = fs.statSync(this.logFile);
      const length = Math.min(stat.size, maxChars);
      const buffer = Buffer.alloc(length);
      const fd = fs.openSync(this.logFile, 'r');
      try {
        fs.readSync(fd, buffer, 0, length, stat.size - length);
      } finally {
        fs.closeSync(fd);
      }
      return buffer.toString('utf8').replace(/\u001b\[[0-9;]*m/g, '').trim();
    } catch {
      return '';
    }
  }

  _launchServer() {
    if (!fs.existsSync(this.cfg.pythonExe)) {
      throw new Error(`找不到 ComfyUI 的 Python：${this.cfg.pythonExe}。请在 DSH 插件配置 comfy-video 的 pythonExe 中修正。`);
    }
    if (!fs.existsSync(path.join(this.cfg.comfyDir, 'main.py'))) {
      throw new Error(`找不到 ComfyUI 的 main.py：${this.cfg.comfyDir}。请在 DSH 插件配置 comfy-video 的 comfyDir 中修正。`);
    }
    fs.mkdirSync(path.dirname(this.logFile), { recursive: true });
    const outFd = fs.openSync(this.logFile, 'a');
    let child;
    try {
      child = spawn(
        this.cfg.pythonExe,
        ['main.py', '--listen', this.cfg.host, '--port', String(this.cfg.port), ...(this.cfg.enableManager ? ['--enable-manager'] : [])],
        {
          cwd: this.cfg.comfyDir,
          detached: true,
          windowsHide: true,
          stdio: ['ignore', outFd, outFd],
          env: process.env,
        },
      );
    } finally {
      fs.closeSync(outFd);
    }
    child.on('error', (error) => {
      this._lastSpawnError = error.message;
    });
    child.unref();
    this._child = child;
    this._launchCount += 1;
    this._lastSpawnError = null;
    this.log('info', `已启动 ComfyUI 后台进程 pid=${child.pid}，日志 ${this.logFile}`);
    return child;
  }

  async ensureServer({ signal } = {}) {
    const current = await this.serverHealth({ signal });
    if (current.running) return { started: false, health: current };
    if (!this.cfg.autoStart) {
      throw new Error(`ComfyUI 未运行（${this.baseUrl}）。请启动 ComfyUI，或把插件配置 autoStart 设为 true。`);
    }
    if (signal?.aborted) throw new Error('操作已取消');
    let child = this._child;
    if (!child || child.exitCode !== null || this._lastSpawnError) child = this._launchServer();
    const deadline = Date.now() + this.cfg.startTimeoutMs;
    while (Date.now() < deadline) {
      if (signal?.aborted) throw new Error('操作已取消');
      const health = await this.serverHealth({ timeoutMs: 1500, signal });
      if (health.running) return { started: true, pid: child.pid, health };
      if (this._lastSpawnError) {
        throw new Error(`无法启动 ComfyUI：${this._lastSpawnError}。日志：${this.logFile}`);
      }
      if (child.exitCode !== null) {
        throw new Error(`ComfyUI 启动进程已退出（exit ${child.exitCode}）。日志：${this.logFile}\n${this._tailLog()}`);
      }
      await delay(1000, signal);
    }
    throw new Error(`等待 ComfyUI 启动超时（${Math.round(this.cfg.startTimeoutMs / 1000)} 秒）。日志：${this.logFile}\n${this._tailLog()}`);
  }

  async getQueue({ signal, timeoutMs = 15000 } = {}) {
    const data = await this._json('/queue', { timeoutMs, signal });
    const running = Array.isArray(data?.queue_running) ? data.queue_running : [];
    const pending = Array.isArray(data?.queue_pending) ? data.queue_pending : [];
    return {
      running: running.length,
      pending: pending.length,
      runningIds: running.map((item) => (Array.isArray(item) ? item[1] : item?.prompt_id)).filter(Boolean),
      pendingIds: pending.map((item) => (Array.isArray(item) ? item[1] : item?.prompt_id)).filter(Boolean),
    };
  }

  _getTemplate() {
    if (this._template) return this._template;
    const templateFile = DEFAULT_TEMPLATE;
    if (!fs.existsSync(templateFile)) {
      throw new Error(`缺少视频工作流模板：${templateFile}（请重新安装插件）`);
    }
    const data = JSON.parse(fs.readFileSync(templateFile, 'utf8'));
    if (!data?.prompt || !data.prompt['8'] || !data.prompt['5'] || !data.prompt['20']) {
      throw new Error(`视频工作流模板格式不正确：${templateFile}`);
    }
    this._template = data;
    return data;
  }

  _buildWorkflow(spec, jobId) {
    if (spec.model === 'minimax_h3' || spec.model === 'fast_h3_v2') {
      return this._buildH3Workflow(spec, jobId, spec.model === 'fast_h3_v2');
    }
    if (spec.model !== 'ltx25') throw new Error(`不支持的模型：${spec.model}`);
    const template = this._getTemplate();
    const workflow = JSON.parse(JSON.stringify(template.prompt));
    const inputs = (nodeId) => {
      const node = workflow[nodeId];
      if (!node?.inputs) throw new Error(`视频工作流模板缺少节点 ${nodeId}`);
      return node.inputs;
    };
    inputs('5').text = spec.prompt;
    inputs('6').text = spec.negativePrompt;
    inputs('7').frame_rate = spec.fps;
    Object.assign(inputs('8'), { width: spec.width, height: spec.height, length: spec.frames, batch_size: 1 });
    Object.assign(inputs('9'), { frames_number: spec.frames, frame_rate: spec.fps, batch_size: 1 });
    inputs('11').noise_seed = spec.seed;
    inputs('19').fps = spec.fps;
    if (!spec.audio) delete inputs('19').audio;
    Object.assign(inputs('20'), { format: 'mp4', filename_prefix: `comfy_video/${jobId}` });
    return workflow;
  }

  _buildH3Workflow(spec, jobId, fast) {
    const unetName = fast
      ? 'fastvideo_fasth3_8step_v2_pruned_nvfp4.safetensors'
      : 'minimax_h3_fl2va_pruned_int8_convrot.safetensors';
    const workflow = {
      '1': { class_type: 'UNETLoader', inputs: { unet_name: unetName, weight_dtype: 'default' } },
      '2': {
        class_type: 'CLIPLoader',
        inputs: { clip_name: 'qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors', type: 'minimax', device: 'default' },
      },
      '3': { class_type: 'VAELoader', inputs: { vae_name: 'minimax_h3_video_vae_int8_convrot.safetensors' } },
      '4': { class_type: 'VAELoader', inputs: { vae_name: 'minimax_h3_audio_vae_fp32.safetensors' } },
      '5': {
        class_type: 'MiniMaxH3ImageToVideo',
        inputs: {
          clip: ['2', 0],
          vae: ['3', 0],
          prompt: spec.prompt,
          width: spec.width,
          height: spec.height,
          length: spec.frames,
        },
      },
      '6': { class_type: 'BasicGuider', inputs: { model: ['1', 0], conditioning: ['5', 0] } },
      '7': {
        class_type: 'BasicScheduler',
        inputs: { model: ['1', 0], scheduler: 'simple', steps: fast ? 8 : 20, denoise: 1.0 },
      },
      '8': { class_type: 'KSamplerSelect', inputs: { sampler_name: 'res_multistep' } },
      '9': { class_type: 'RandomNoise', inputs: { noise_seed: spec.seed } },
      '10': {
        class_type: 'SamplerCustomAdvanced',
        inputs: {
          noise: ['9', 0],
          guider: ['6', 0],
          sampler: ['8', 0],
          sigmas: ['7', 0],
          latent_image: ['5', 1],
        },
      },
      '11': { class_type: 'VAEDecode', inputs: { samples: ['10', 0], vae: ['3', 0] } },
      '13': { class_type: 'CreateVideo', inputs: { images: ['11', 0], fps: spec.fps } },
      '14': {
        class_type: 'SaveVideo',
        inputs: { video: ['13', 0], filename_prefix: `comfy_video/${jobId}`, format: 'mp4' },
      },
    };
    if (spec.audio) {
      workflow['12'] = { class_type: 'VAEDecodeAudio', inputs: { samples: ['10', 0], vae: ['4', 0] } };
      workflow['13'].inputs.audio = ['12', 0];
    }
    if (fast) {
      workflow['15'] = {
        class_type: 'MiniMaxH3SigmaShift',
        inputs: { model: ['1', 0], shift_video: 10.0, shift_audio: 3.0 },
      };
      workflow['16'] = {
        class_type: 'ModelAttentionBackend',
        inputs: { model: ['15', 0], attention: 'comfy kitchen attention' },
      };
      workflow['17'] = {
        class_type: 'BlockSparseAttention',
        inputs: {
          model: ['16', 0],
          selection: 'vsa',
          'selection.keep_percent': 10.0,
          start_percent: 0.2,
          end_percent: 1.0,
          dense_blocks: '',
          min_tokens: 12288,
          extra_tokens: 256,
          sink_conditioning: 'exact_kv_and_rows',
          verbose: false,
        },
      };
      workflow['6'].inputs.model = ['17', 0];
      workflow['7'].inputs.model = ['17', 0];
    }
    return workflow;
  }

  async _submitSpec(spec, { signal } = {}) {
    const ensured = await this.ensureServer({ signal });
    const jobId = makeJobId();
    const workflow = this._buildWorkflow(spec, jobId);
    let result;
    try {
      result = await this._json('/prompt', {
        method: 'POST',
        body: { prompt: workflow, client_id: this.clientId },
        timeoutMs: 60000,
        signal,
      });
    } catch (error) {
      throw new Error(`提交到 ComfyUI 失败：${error.message}`);
    }
    if (result?.node_errors && Object.keys(result.node_errors).length > 0) {
      throw new Error(`ComfyUI 拒绝了工作流：${extractErrorMessage(JSON.stringify({ node_errors: result.node_errors }))}`);
    }
    const promptId = result?.prompt_id;
    if (!promptId) throw new Error('ComfyUI 没有返回 prompt_id，提交失败');
    const now = new Date().toISOString();
    const job = {
      id: jobId,
      promptId,
      status: 'queued',
      createdAt: now,
      updatedAt: now,
      startedAt: null,
      completedAt: null,
      prompt: spec.prompt,
      negativePrompt: spec.negativePrompt,
      model: spec.model,
      modelTitle: spec.modelTitle,
      modelReason: spec.modelReason,
      preset: spec.preset,
      width: spec.width,
      height: spec.height,
      frames: spec.frames,
      fps: spec.fps,
      seed: spec.seed,
      audio: spec.audio,
      outputName: spec.outputName,
      outputPath: null,
      outputFile: null,
      bytes: null,
      error: null,
      serverStarted: Boolean(ensured.started),
    };
    this.jobs.set(jobId, job);
    this._persist();
    this.log('info', `任务 ${jobId} 已提交：model=${spec.model} prompt_id=${promptId} ${spec.width}×${spec.height} ${spec.frames}帧@${spec.fps}fps audio=${spec.audio}`);
    return job;
  }

  async submitGeneration(args, { signal } = {}) {
    return await this._submitSpec(resolveGenerationSpec(args), { signal });
  }

  viewJob(job) {
    const end = job.completedAt ? Date.parse(job.completedAt) : (isTerminalStatus(job.status) ? Date.parse(job.updatedAt) : Date.now());
    const elapsed = Math.max(0, (end - Date.parse(job.createdAt)) / 1000);
    return {
      job_id: job.id,
      status: job.status,
      output_path: job.outputPath ?? null,
      file_name: job.outputFile ?? null,
      bytes: job.bytes ?? null,
      model: job.model ?? 'ltx25',
      model_title: job.modelTitle ?? (MODEL_CATALOG[job.model] ?? MODEL_CATALOG.ltx25).title,
      model_reason: job.modelReason ?? null,
      preset: job.preset,
      width: job.width,
      height: job.height,
      frames: job.frames,
      fps: job.fps,
      duration_seconds: Math.round((job.frames / job.fps) * 100) / 100,
      seed: job.seed,
      audio: Boolean(job.audio),
      elapsed_seconds: Math.round(elapsed * 10) / 10,
      error: job.error ?? null,
      prompt_preview: job.prompt.length > 160 ? `${job.prompt.slice(0, 157)}...` : job.prompt,
      created_at: job.createdAt,
    };
  }

  async generate(args, { signal } = {}) {
    const spec = resolveGenerationSpec(args);
    if (this._missingModelFiles(spec.model).length > 0) {
      if (!this.cfg.autoDownload) {
        throw new Error(`模型 ${spec.model} 还有文件未安装。请先调用 comfy_video_install_model（model="${spec.model}"）完成下载。`);
      }
      const state = await this.installModel(spec.model, { waitSeconds: 0, signal });
      if (state.status !== 'ready') {
        return {
          job_id: null,
          status: state.status === 'failed' ? 'model_download_failed' : 'model_downloading',
          model: spec.model,
          model_title: spec.modelTitle,
          model_reason: spec.modelReason,
          download: state.download ?? null,
          message: state.status === 'failed'
            ? `模型下载失败：${state.message}`
            : `所选最佳模型 ${spec.model} 尚未安装，已自动开始后台下载；尚未提交视频任务。请反复调用 comfy_video_install_model（model="${spec.model}"，wait_seconds=30~60）直到 status="ready"，然后再次调用 comfy_video_generate 提交同一请求。`,
        };
      }
    }
    const job = await this._submitSpec(spec, { signal });
    if (spec.waitSeconds > 0 && !signal?.aborted) {
      await this.waitForJob(job.id, spec.waitSeconds, { signal });
    }
    return this.viewJob(this.jobs.get(job.id));
  }

  async refreshJob(jobId) {
    const job = this._requireJob(jobId);
    if (isTerminalStatus(job.status)) return job;
    let history;
    try {
      history = await this._json(`/history/${encodeURIComponent(job.promptId)}`, { timeoutMs: 20000 });
    } catch (error) {
      throw new Error(`读取 ComfyUI 历史失败：${error.message}`);
    }
    const entry = history?.[job.promptId];
    if (entry) {
      const statusStr = entry?.status?.status_str;
      if (statusStr === 'error') {
        job.status = 'failed';
        job.error = extractHistoryError(entry);
        job.updatedAt = new Date().toISOString();
        job.completedAt = job.updatedAt;
        this._persist();
        return job;
      }
      if (statusStr === 'success') {
        try {
          await this._finalizeJob(job, entry);
        } catch (error) {
          job.status = 'failed';
          job.error = `任务完成但保存输出失败：${error.message}`;
          job.updatedAt = new Date().toISOString();
          job.completedAt = job.updatedAt;
          this._persist();
        }
        return job;
      }
    }
    try {
      const queue = await this.getQueue();
      if (queue.runningIds.includes(job.promptId)) {
        if (job.status !== 'running') {
          job.status = 'running';
          job.startedAt = job.startedAt || new Date().toISOString();
        }
      } else if (queue.pendingIds.includes(job.promptId)) {
        job.status = 'queued';
      } else if (!entry) {
        const ageMs = Date.now() - Date.parse(job.createdAt);
        if (ageMs > 30000) {
          job.status = 'failed';
          job.error = 'ComfyUI 的队列和历史记录中都找不到此任务（可能服务重启过，任务已丢失）。请重新提交。';
          job.completedAt = new Date().toISOString();
        }
      }
    } catch (error) {
      throw new Error(`读取 ComfyUI 队列失败：${error.message}`);
    }
    job.updatedAt = new Date().toISOString();
    this._persist();
    return job;
  }

  _outputPathFor(job, ext) {
    fs.mkdirSync(this.cfg.outputDir, { recursive: true });
    const base = (job.outputName || job.id).replace(/[<>:"/\\|?*\u0000-\u001f]/g, '_').replace(/[. ]+$/g, '') || job.id;
    let candidate = path.join(this.cfg.outputDir, `${base}${ext}`);
    let suffix = 2;
    while (fs.existsSync(candidate)) {
      candidate = path.join(this.cfg.outputDir, `${base}-${suffix}${ext}`);
      suffix += 1;
    }
    return candidate;
  }

  async _finalizeJob(job, entry) {
    const refs = findVideoRefs(entry?.outputs);
    if (refs.length === 0) throw new Error('输出里没有 .mp4 / .webm / .mov 文件');
    const ref = refs[0];
    const query = new URLSearchParams({ filename: ref.filename, subfolder: ref.subfolder || '', type: ref.type || 'output' });
    const buffer = await this._buffer(`/view?${query.toString()}`, { timeoutMs: 120000 });
    if (buffer.length === 0) throw new Error('下载到的视频文件为空');
    const ext = (path.extname(ref.filename).toLowerCase() || '.mp4');
    const target = this._outputPathFor(job, ext);
    fs.writeFileSync(target, buffer, { flag: 'wx' });
    job.status = 'completed';
    job.outputPath = target;
    job.outputFile = path.basename(target);
    job.bytes = buffer.length;
    job.error = null;
    job.completedAt = new Date().toISOString();
    job.updatedAt = job.completedAt;
    this._persist();
    this.log('info', `任务 ${job.id} 完成：${target}（${buffer.length} bytes）`);
  }

  async waitForJob(jobId, seconds = 60, { signal } = {}) {
    this._requireJob(jobId);
    const total = Math.max(0, Math.min(300, asNumber(seconds, 'seconds')));
    const deadline = Date.now() + total * 1000;
    let lastError = null;
    for (;;) {
      try {
        await this.refreshJob(jobId);
        lastError = null;
      } catch (error) {
        lastError = error;
        const health = await this.serverHealth({ timeoutMs: 1500, signal });
        if (!health.running) {
          this.markJobLost(jobId, `ComfyUI 服务连接中断，任务已丢失（${error.message}）。请重新提交；下次 comfy_video_generate 会自动再启动服务。`);
          break;
        }
        // The server is still answering health checks; treat this as a transient poll failure.
      }
      const job = this._requireJob(jobId);
      if (isTerminalStatus(job.status)) break;
      if (signal?.aborted) break;
      const remaining = deadline - Date.now();
      if (remaining <= 0) break;
      await delay(Math.min(1200, remaining), signal);
      if (signal?.aborted) break;
    }
    const job = this._requireJob(jobId);
    if (lastError && !isTerminalStatus(job.status)) {
      throw new Error(`等待任务时无法读取 ComfyUI 状态：${lastError.message}`);
    }
    return this.viewJob(job);
  }

  markJobLost(jobId, message) {
    const job = this._requireJob(jobId);
    if (isTerminalStatus(job.status)) return job;
    job.status = 'failed';
    job.error = message;
    job.completedAt = new Date().toISOString();
    job.updatedAt = job.completedAt;
    this._persist();
    this.log('warn', `任务 ${job.id} 已标记失败：${message}`);
    return job;
  }

  async overview() {
    const health = await this.serverHealth({ timeoutMs: 1500 });
    let queue = null;
    if (health.running) {
      try {
        queue = await this.getQueue({ timeoutMs: 5000 });
      } catch (error) {
        queue = { error: error.message };
      }
      for (const job of [...this.jobs.values()].filter((item) => !isTerminalStatus(item.status)).slice(0, 5)) {
        try {
          await this.refreshJob(job.id);
        } catch {
          // The overview still reports the last known state.
        }
      }
    }
    const recent = [...this.jobs.values()]
      .sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
      .slice(0, 8)
      .map((job) => this.viewJob(job));
    return {
      server: {
        running: health.running,
        url: this.baseUrl,
        version: health.version ?? null,
        device: health.device ?? null,
        vram_total_mb: health.vram_total_mb ?? null,
        vram_free_mb: health.vram_free_mb ?? null,
        error: health.error ?? null,
        queue,
      },
      catalog: this.catalogView({ includePresets: false }),
      recent_jobs: recent,
      output_dir: this.cfg.outputDir,
      auto_start: this.cfg.autoStart,
    };
  }

  async cancelJob(jobId) {
    const job = this._requireJob(jobId);
    if (isTerminalStatus(job.status)) {
      return { ...this.viewJob(job), cancel_action: 'none', message: '任务已经结束，无需取消。' };
    }
    let action;
    try {
      await this.refreshJob(jobId);
      if (isTerminalStatus(job.status)) {
        return { ...this.viewJob(job), cancel_action: 'none', message: '任务刚好已经结束。' };
      }
      const queue = await this.getQueue();
      if (queue.pendingIds.includes(job.promptId)) {
        await this._json('/queue', { method: 'POST', body: { delete: [job.promptId] }, timeoutMs: 15000 });
        action = 'removed_from_queue';
      } else if (queue.runningIds.includes(job.promptId)) {
        await this._json('/interrupt', { method: 'POST', body: { prompt_id: job.promptId }, timeoutMs: 15000 });
        action = 'interrupted';
      } else {
        action = 'marked_cancelled_not_in_queue';
      }
    } catch (error) {
      action = `marked_cancelled_offline: ${error.message}`;
    }
    job.status = 'cancelled';
    job.error = null;
    job.completedAt = new Date().toISOString();
    job.updatedAt = job.completedAt;
    this._persist();
    return { ...this.viewJob(job), cancel_action: action, message: '已请求取消任务。' };
  }
}

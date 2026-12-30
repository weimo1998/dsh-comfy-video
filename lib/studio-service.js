// StudioService extends the original text-to-video ComfyUI client with a
// generic, template-driven workflow runner (image/video/audio inputs, image /
// video / audio outputs, upload support and local output paths).

import fs from 'node:fs';
import path from 'node:path';
import { randomBytes, randomInt } from 'node:crypto';
import { ComfyVideoService, isTerminalStatus } from './comfy-client.js';
import { STUDIO_TEMPLATES, STUDIO_TEMPLATE_IDS, getStudioTemplate } from './studio-templates.js';

const MAX_WAIT_SECONDS = 120;
const DEFAULT_WAIT_SECONDS = 30;
const MAX_SEED = 2147483647;

const VIDEO_EXT = /\.(mp4|webm|mov|mkv)$/i;
const AUDIO_EXT = /\.(flac|wav|mp3|opus|m4a|ogg|aac)$/i;
const IMAGE_EXT = /\.(png|jpe?g|webp)$/i;
const MODEL3D_EXT = /\.(glb|gltf|obj|stl|spz|ply|splat|ksplat)$/i;

function asNumber(value, label) {
  const number = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
  if (typeof number !== 'number' || !Number.isFinite(number)) {
    throw new Error(`${label} 必须是数字（收到 ${JSON.stringify(value)}）`);
  }
  return number;
}

function asInt(value, label) {
  const number = asNumber(value, label);
  if (!Number.isInteger(number)) throw new Error(`${label} 必须是整数`);
  return number;
}

function makeJobId(date = new Date()) {
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}-${pad(date.getHours())}${pad(date.getMinutes())}${pad(date.getSeconds())}`;
  return `cv-${stamp}-${randomBytes(2).toString('hex')}`;
}

function sanitizeOutputName(raw) {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== 'string') throw new Error('output_name 必须是字符串');
  const trimmed = raw.trim();
  if (!trimmed) throw new Error('output_name 不能为空字符串');
  if (trimmed.length > 120) throw new Error('output_name 过长（最多 120 字符）');
  if (/[\\/:*?"<>|\u0000-\u001f]/.test(trimmed)) throw new Error('output_name 只能是文件名，不能包含路径分隔符或 : * ? " < > | 等字符');
  if (trimmed === '.' || trimmed === '..') throw new Error('output_name 无效');
  return trimmed.replace(/\.(mp4|webm|mov|mkv|flac|wav|mp3|opus|m4a|ogg|aac|png|jpe?g|webp|glb|gltf|obj|stl|spz|ply|splat|ksplat)$/i, '');
}

function isRefObject(value) {
  return value && typeof value === 'object' && typeof value.filename === 'string' && typeof value.type === 'string';
}

function collectOutputRefs(outputs) {
  const found = [];
  const seen = new Set();
  const visit = (value) => {
    if (Array.isArray(value)) {
      value.forEach(visit);
      return;
    }
    if (value && typeof value === 'object') {
      if (isRefObject(value)) {
        const key = `${value.type}|${value.subfolder ?? ''}|${value.filename}`;
        if (!seen.has(key)) {
          seen.add(key);
          found.push({ filename: value.filename, subfolder: value.subfolder ?? '', type: value.type });
        }
        return;
      }
      Object.values(value).forEach(visit);
    }
  };
  visit(outputs);
  return found;
}

export class StudioService extends ComfyVideoService {
  constructor(config = {}, logger = null, gpuLock = null) {
    super(config, logger);
    this.gpuLock = gpuLock;
  }

  // ------------------------------------------------------------------
  // Asset upload
  // ------------------------------------------------------------------
  async uploadInput(inputPath, label = 'input') {
    if (typeof inputPath !== 'string' || inputPath.trim() === '') throw new Error(`${label} 必须是文件路径`);
    const abs = path.resolve(inputPath.trim());
    if (!fs.existsSync(abs)) throw new Error(`找不到输入文件：${abs}`);
    const stat = fs.statSync(abs);
    if (!stat.isFile()) throw new Error(`输入路径不是文件：${abs}`);
    const buffer = fs.readFileSync(abs);
    if (buffer.length === 0) throw new Error(`输入文件为空：${abs}`);
    if (typeof FormData === 'undefined' || typeof Blob === 'undefined') {
      throw new Error('当前 Node 运行时不支持 FormData/Blob，无法上传输入文件');
    }
    const form = new FormData();
    form.append('image', new Blob([buffer]), path.basename(abs));
    form.append('type', 'input');
    form.append('overwrite', 'true');
    let response;
    try {
      response = await fetch(`${this.baseUrl}/upload/image`, { method: 'POST', body: form });
    } catch (error) {
      throw new Error(`上传输入文件失败（${path.basename(abs)}）：${error.message}`);
    }
    if (!response.ok) {
      let text = '';
      try { text = await response.text(); } catch { /* ignore */ }
      throw new Error(`上传输入文件被 ComfyUI 拒绝（HTTP ${response.status}）：${text.slice(0, 500)}`);
    }
    const data = await response.json();
    if (!data || typeof data.name !== 'string') throw new Error(`上传输入文件返回格式异常：${JSON.stringify(data).slice(0, 300)}`);
    return data.subfolder ? `${data.subfolder}/${data.name}` : data.name;
  }

  async _prepareAssets(template, args, { signal } = {}) {
    const assets = {};
    const uploadedCache = new Map();
    const upload = async (file, label) => {
      const key = path.resolve(String(file));
      if (uploadedCache.has(key)) return uploadedCache.get(key);
      const name = await this.uploadInput(file, label);
      uploadedCache.set(key, name);
      return name;
    };
    const spec = template.assets || {};
    for (const [key, def] of Object.entries(spec)) {
      if (signal?.aborted) throw new Error('操作已取消');
      if (key === 'reference_images') {
        let list = args.reference_images;
        if (typeof list === 'string') list = [list];
        if (!Array.isArray(list) || list.length === 0) throw new Error('reference_images 必须是非空数组（1–9 个图片路径）');
        if (list.length < (def.min ?? 1) || list.length > (def.max ?? 9)) {
          throw new Error(`reference_images 数量必须在 ${def.min ?? 1}–${def.max ?? 9} 之间（收到 ${list.length}）`);
        }
        assets.reference_images = [];
        for (const [index, file] of list.entries()) {
          assets.reference_images.push(await upload(file, `reference_images[${index}]`));
        }
      } else if (def.required || args[key] !== undefined) {
        if (typeof args[key] !== 'string' || args[key].trim() === '') throw new Error(`缺少必需的素材参数 ${key}（本地文件路径）`);
        assets[key] = await upload(args[key], key);
      }
    }
    return assets;
  }

  // ------------------------------------------------------------------
  // Argument resolution
  // ------------------------------------------------------------------
  resolveWorkflowArgs(templateId, rawArgs) {
    const template = getStudioTemplate(String(templateId));
    if (!rawArgs || typeof rawArgs !== 'object' || Array.isArray(rawArgs)) throw new Error('参数必须是一个对象');
    const args = { ...rawArgs };

    let prompt = '';
    if (args.prompt !== undefined) {
      if (typeof args.prompt !== 'string') throw new Error('prompt 必须是字符串');
      prompt = args.prompt.trim();
    }
    if (prompt.length > 5000) throw new Error('prompt 过长（最多 5000 字符）');
    const needsPrompt = !['seedvr2_upscale', 'rife_interpolate', 'relayvsr_upscale',
      'hunyuan3d_2_1', 'pixal3d', 'trellis2', 'triposplat', 'direct3d_v3'].includes(template.id);
    if (needsPrompt && !prompt) throw new Error('prompt 不能为空：请描述视频画面、动作、镜头和风格');
    args.prompt = prompt;

    if (args.negative_prompt !== undefined) {
      if (typeof args.negative_prompt !== 'string') throw new Error('negative_prompt 必须是字符串');
      args.negativePrompt = args.negative_prompt.slice(0, 2000);
    } else {
      args.negativePrompt = '';
    }

    let seed;
    if (args.seed === undefined || args.seed === null) seed = randomInt(0, MAX_SEED);
    else {
      seed = asInt(args.seed, 'seed');
      if (seed < 0 || seed > MAX_SEED) throw new Error('seed 必须是 0–2147483647 的整数');
    }
    args.seed = seed;

    let waitSeconds = DEFAULT_WAIT_SECONDS;
    if (args.wait_seconds !== undefined) waitSeconds = Math.max(0, Math.min(MAX_WAIT_SECONDS, asNumber(args.wait_seconds, 'wait_seconds')));
    args.waitSeconds = waitSeconds;

    args.outputName = sanitizeOutputName(args.output_name);
    args.outputDir = args.output_dir === undefined ? this.cfg.outputDir : path.resolve(String(args.output_dir));

    if (args.steps !== undefined) {
      args.steps = asInt(args.steps, 'steps');
      if (args.steps < 1 || args.steps > 100) throw new Error('steps 必须在 1–100 之间');
    }
    if (args.audio !== undefined && typeof args.audio !== 'boolean') throw new Error('audio 必须是布尔值 true/false');

    const c = template.constraints;
    if (c && c.framesRule) {
      const rule = c.framesRule;
      const fps = args.fps === undefined ? c.fps : asInt(args.fps, 'fps');
      if (fps <= 0 || fps > 120) throw new Error('fps 必须在 1–120 之间');
      if (template.family === 'minimax_h3' && fps !== 24) throw new Error('MiniMax H3 / HyperFlow / FastH3 只支持 fps=24');
      let frames;
      if (args.frames !== undefined && args.duration_seconds !== undefined) throw new Error('frames 和 duration_seconds 只能指定一个');
      if (args.frames !== undefined) {
        frames = asInt(args.frames, 'frames');
        if (frames < rule.min || frames > rule.max || (frames - rule.offset) % rule.step !== 0) {
          throw new Error(`该模板 frames 必须是 ${rule.offset}+k×${rule.step}，且在 ${rule.min}–${rule.max} 之间`);
        }
      } else if (args.duration_seconds !== undefined) {
        const seconds = asNumber(args.duration_seconds, 'duration_seconds');
        const target = seconds * fps;
        const k = Math.round((target - rule.offset) / rule.step);
        frames = rule.offset + Math.min(Math.floor((rule.max - rule.offset) / rule.step), Math.max(Math.ceil((rule.min - rule.offset) / rule.step), k)) * rule.step;
        if (Math.abs(frames / fps - seconds) > 0.5) throw new Error(`该模板无法贴近 ${seconds} 秒（最近 ${(frames / fps).toFixed(2)} 秒）`);
      } else frames = c.defaultFrames;
      let width = args.width === undefined ? c.defaultWidth : asNumber(args.width, 'width');
      let height = args.height === undefined ? c.defaultHeight : asNumber(args.height, 'height');
      if (c.snap) {
        width = Math.ceil(width / c.snap) * c.snap;
        height = Math.ceil(height / c.snap) * c.snap;
      }
      if (!Number.isFinite(width) || !Number.isFinite(height) || width < c.minDim || height < c.minDim || width > c.maxDim || height > c.maxDim) {
        throw new Error(`width/height 必须在 ${c.minDim}–${c.maxDim} 之间`);
      }
      if (width * height > c.maxPixels) throw new Error(`分辨率 ${width}×${height} 超过该模板的 ${c.maxPixels} 像素上限`);
      const audio = args.audio === undefined ? Boolean(c.audio) : args.audio;
      Object.assign(args, { fps, frames, width, height, audio });
      args.steps = args.steps ?? template.defaultSteps;
      return args;
    }

    // Non-video templates
    switch (template.id) {
      case 'ace_step_music': {
        if (args.lyrics !== undefined && typeof args.lyrics !== 'string') throw new Error('lyrics 必须是字符串');
        args.lyrics = args.lyrics ?? '';
        args.duration = args.duration_seconds === undefined ? 30 : asNumber(args.duration_seconds, 'duration_seconds');
        if (args.duration < 5 || args.duration > 240) throw new Error('音乐时长 duration_seconds 必须在 5–240 秒之间');
        args.steps = args.steps ?? template.defaultSteps;
        args.cfg = args.cfg === undefined ? 1 : asNumber(args.cfg, 'cfg');
        if (args.format !== undefined && !['flac', 'mp3', 'opus'].includes(args.format)) throw new Error('format 只能是 flac / mp3 / opus');
        return args;
      }
      case 'ideogram_t2i': {
        let width = args.width === undefined ? 1920 : asNumber(args.width, 'width');
        let height = args.height === undefined ? 1088 : asNumber(args.height, 'height');
        width = Math.ceil(width / 32) * 32;
        height = Math.ceil(height / 32) * 32;
        if (width < 256 || height < 256 || width > 4096 || height > 4096) throw new Error('width/height 必须在 256–4096 之间（向上取整到 32 的倍数）');
        if (width * height > 16 * 1024 * 1024) throw new Error('图像分辨率超过 16MP 上限');
        args.width = width;
        args.height = height;
        args.steps = args.steps ?? template.defaultSteps;
        if (args.magic_prompt !== undefined && typeof args.magic_prompt !== 'boolean') throw new Error('magic_prompt 必须是布尔值');
        return args;
      }
      case 'hunyuan3d_2_1': {
        args.steps = args.steps ?? 30;
        args.latent_resolution = args.latent_resolution === undefined ? 4096 : asInt(args.latent_resolution, 'latent_resolution');
        if (args.latent_resolution < 2048 || args.latent_resolution > 8192) throw new Error('latent_resolution 必须在 2048–8192 之间');
        args.octree_resolution = args.octree_resolution === undefined ? 256 : asInt(args.octree_resolution, 'octree_resolution');
        if (args.octree_resolution < 128 || args.octree_resolution > 512) throw new Error('octree_resolution 必须在 128–512 之间');
        args.threshold = args.threshold === undefined ? 0.6 : asNumber(args.threshold, 'threshold');
        if (args.threshold < 0 || args.threshold > 1) throw new Error('threshold 必须在 0–1 之间');
        args.algorithm = args.algorithm === undefined ? 'surface net' : String(args.algorithm);
        if (!['surface net', 'basic'].includes(args.algorithm)) throw new Error('algorithm 只能是 surface net 或 basic');
        return args;
      }
      case 'pixal3d':
      case 'trellis2': {
        // Fixed 4-stage pipeline (structure/shape/upsample/texture); seeds are derived from args.seed.
        return args;
      }
      case 'triposplat': {
        args.steps = args.steps ?? 20;
        args.num_gaussians = args.num_gaussians === undefined ? 262144 : asInt(args.num_gaussians, 'num_gaussians');
        if (args.num_gaussians < 16384 || args.num_gaussians > 1048576 || args.num_gaussians % 32 !== 0) {
          throw new Error('num_gaussians 必须在 16384–1048576 之间且为 32 的倍数');
        }
        if (args.export_mesh !== undefined && typeof args.export_mesh !== 'boolean') throw new Error('export_mesh 必须是布尔值 true/false');
        args.export_mesh = args.export_mesh !== false;
        return args;
      }
      case 'direct3d_v3': {
        args.steps = args.steps ?? 15;
        return args;
      }
      case 'wan22_s2v_long': {
        args.width = args.width === undefined ? 640 : asNumber(args.width, 'width');
        args.height = args.height === undefined ? 640 : asNumber(args.height, 'height');
        if (args.width < 256 || args.height < 256 || args.width > 1024 || args.height > 1024) throw new Error('wan22_s2v_long 的 width/height 必须在 256–1024 之间');
        args.fps = 16;
        args.frames = 238;
        args.steps = args.steps ?? 4;
        args.cfg = args.cfg === undefined ? 1 : asNumber(args.cfg, 'cfg');
        return args;
      }
      case 'seedvr2_upscale': {
        args.multiplier = args.multiplier === undefined ? 2 : asNumber(args.multiplier, 'multiplier');
        if (args.multiplier <= 0 || args.multiplier > 4) throw new Error('multiplier 必须在 0–4 之间');
        args.overlap = args.overlap === undefined ? 4 : asInt(args.overlap, 'overlap');
        if (args.overlap < 0 || args.overlap > 32) throw new Error('overlap 必须在 0–32 之间');
        args.seed = args.seed === undefined ? 42 : args.seed;
        args.color = args.color === undefined ? 'lab' : String(args.color);
        args.seedvr_model = args.seedvr_model === undefined ? '3b' : String(args.seedvr_model);
        if (!['3b', '7b'].includes(args.seedvr_model)) throw new Error('seedvr_model 只能是 3b 或 7b');
        args.keep_audio = args.keep_audio !== false;
        args.audio = args.keep_audio;
        if (typeof args.video !== 'string' || !args.video.trim()) throw new Error('缺少 video 参数（本地视频文件路径）');
        return args;
      }
      case 'relayvsr_upscale': {
        args.detail = args.detail === undefined ? 1.0 : asNumber(args.detail, 'detail');
        args.keep_audio = args.keep_audio !== false;
        args.audio = args.keep_audio;
        if (typeof args.video !== 'string' || !args.video.trim()) throw new Error('缺少 video 参数（本地视频文件路径）');
        return args;
      }
      case 'rife_interpolate': {
        args.multiplier = args.multiplier === undefined ? 2 : asInt(args.multiplier, 'multiplier');
        if (args.multiplier < 2 || args.multiplier > 4) throw new Error('multiplier 必须是 2–4 的整数');
        args.fps = args.fps === undefined ? 48 : asNumber(args.fps, 'fps');
        if (args.fps <= 0 || args.fps > 240) throw new Error('fps 必须在 1–240 之间');
        if (args.rife_model !== undefined) args.rife_model = String(args.rife_model);
        args.keep_audio = args.keep_audio !== false;
        args.audio = args.keep_audio;
        if (typeof args.video !== 'string' || !args.video.trim()) throw new Error('缺少 video 参数（本地视频文件路径）');
        return args;
      }
      default:
        throw new Error(`模板 ${template.id} 缺少约束定义`);
    }
  }

  // ------------------------------------------------------------------
  // Job lifecycle
  // ------------------------------------------------------------------
  async _submitSpec(spec, options = {}) {
    let gpuHeld = false;
    const lockLabel = 'comfy:t2v';
    if (this.gpuLock) {
      await this.gpuLock.acquire(lockLabel, { waitMs: 1800000 });
      gpuHeld = true;
    }
    try {
      const job = await super._submitSpec(spec, options);
      job._gpuHeld = gpuHeld;
      job._gpuLabel = gpuHeld ? lockLabel : null;
      this._persist();
      return job;
    } catch (error) {
      if (gpuHeld) this.gpuLock.release(lockLabel);
      throw error;
    }
  }

  async runWorkflow(templateId, rawArgs, { signal } = {}) {
    const template = getStudioTemplate(String(templateId));
    const args = this.resolveWorkflowArgs(template.id, rawArgs);
    if (signal?.aborted) throw new Error('操作已取消');
    const ensured = await this.ensureServer({ signal });
    const assets = await this._prepareAssets(template, args, { signal });
    const jobId = makeJobId();
    const workflow = template.build({ args, assets, jobId });
    let gpuHeld = false;
    const lockLabel = `comfy:${jobId}`;
    if (this.gpuLock) {
      await this.gpuLock.acquire(lockLabel, { waitMs: 1800000 });
      gpuHeld = true;
    }
    let result;
    try {
      result = await this._json('/prompt', {
        method: 'POST',
        body: { prompt: workflow, client_id: this.clientId },
        timeoutMs: 60000,
        signal,
      });
    } catch (error) {
      if (gpuHeld) this.gpuLock.release(lockLabel);
      throw new Error(`提交到 ComfyUI 失败：${error.message}`);
    }
    if (result?.node_errors && Object.keys(result.node_errors).length > 0) {
      if (gpuHeld) this.gpuLock.release(lockLabel);
      throw new Error(`ComfyUI 拒绝了工作流：${JSON.stringify(result.node_errors).slice(0, 1800)}`);
    }
    const promptId = result?.prompt_id;
    if (!promptId) {
      if (gpuHeld) this.gpuLock.release(lockLabel);
      throw new Error('ComfyUI 没有返回 prompt_id，提交失败');
    }
    const now = new Date().toISOString();
    const job = {
      id: jobId,
      promptId,
      status: 'queued',
      createdAt: now,
      updatedAt: now,
      startedAt: null,
      completedAt: null,
      kind: template.id,
      template: template.id,
      templateTitle: template.title,
      family: template.family,
      model: template.family,
      modelTitle: template.title,
      preset: template.id,
      prompt: args.prompt ?? '',
      negativePrompt: args.negativePrompt ?? '',
      width: args.width ?? null,
      height: args.height ?? null,
      frames: args.frames ?? null,
      fps: args.fps ?? null,
      duration: args.duration ?? null,
      seed: args.seed ?? null,
      audio: Boolean(args.audio),
      outputKind: template.kind ?? 'video',
      outputName: args.outputName,
      outputDir: args.outputDir,
      outputPath: null,
      outputFile: null,
      bytes: null,
      error: null,
      serverStarted: Boolean(ensured.started),
      _gpuHeld: gpuHeld,
      _gpuLabel: gpuHeld ? lockLabel : null,
      templateArgs: {
        ...(template.id === 'ace_step_music' ? { lyrics: args.lyrics, bpm: args.bpm, language: args.language, keyscale: args.keyscale, timesignature: args.timesignature, cfg_scale: args.cfg_scale, format: args.format, steps: args.steps, cfg: args.cfg } : {}),
        ...(template.id === 'seedvr2_upscale' ? { multiplier: args.multiplier, overlap: args.overlap, color: args.color, seedvr_model: args.seedvr_model, keep_audio: args.keep_audio } : {}),
        ...(template.id === 'rife_interpolate' ? { multiplier: args.multiplier, rife_model: args.rife_model, keep_audio: args.keep_audio } : {}),
        ...(template.id === 'relayvsr_upscale' ? { detail: args.detail, keep_audio: args.keep_audio } : {}),
        ...(args.steps !== undefined ? { steps: args.steps } : {}),
        ...(template.id === 'triposplat' ? { num_gaussians: args.num_gaussians, export_mesh: args.export_mesh } : {}),
        ...(template.id === 'hunyuan3d_2_1' ? { latent_resolution: args.latent_resolution, octree_resolution: args.octree_resolution, threshold: args.threshold, algorithm: args.algorithm } : {}),
        ...(args.ref_image_size ? { ref_image_size: args.ref_image_size } : {}),
        ...(args.strength !== undefined ? { strength: args.strength } : {}),
      },
    };
    this.jobs.set(jobId, job);
    this._persist();
    this.log('info', `工作流任务 ${jobId} 已提交：${template.id} prompt_id=${promptId} ${args.width ?? ''}×${args.height ?? ''}`);
    if (args.waitSeconds > 0 && !signal?.aborted) {
      await this.waitForJob(jobId, args.waitSeconds, { signal });
    }
    return this.viewJob(this.jobs.get(jobId));
  }

  _releaseGpuForJob(job) {
    if (job?._gpuHeld && this.gpuLock) {
      this.gpuLock.release(job._gpuLabel || undefined);
      job._gpuHeld = false;
    }
  }

  async refreshJob(jobId) {
    const job = await super.refreshJob(jobId);
    if (isTerminalStatus(job.status)) this._releaseGpuForJob(job);
    return job;
  }

  markJobLost(jobId, message) {
    const job = super.markJobLost(jobId, message);
    this._releaseGpuForJob(job);
    return job;
  }

  async cancelJob(jobId) {
    const result = await super.cancelJob(jobId);
    this._releaseGpuForJob(this._requireJob(jobId));
    return result;
  }

  _outputPathFor(job, ext) {
    const dir = job.outputDir || this.cfg.outputDir;
    fs.mkdirSync(dir, { recursive: true });
    const base = (job.outputName || job.id).replace(/[<>:"/\\|?*\u0000-\u001f]/g, '_').replace(/[. ]+$/g, '') || job.id;
    let candidate = path.join(dir, `${base}${ext}`);
    let suffix = 2;
    while (fs.existsSync(candidate)) {
      candidate = path.join(dir, `${base}-${suffix}${ext}`);
      suffix += 1;
    }
    return candidate;
  }

  async _finalizeJob(job, entry) {
    const allRefs = collectOutputRefs(entry?.outputs);
    // ComfyUI history includes read-only preview refs for input-loading nodes
    // (type: "input"). Only files saved under output/temp belong to this job.
    const savedRefs = allRefs.filter((r) => r.type === 'output');
    const refs = savedRefs.length > 0 ? savedRefs : allRefs;
    if (refs.length === 0) throw new Error('输出里没有可下载的文件（video/audio/image）');
    const kind = job.outputKind || 'video';
    if (kind === '3d') {
      const candidates = refs.filter((r) => MODEL3D_EXT.test(r.filename));
      if (candidates.length === 0) throw new Error('输出里没有可下载的 3D 文件（glb/gltf/obj/stl/spz/ply）');
      const rank = (name) => {
        const ext = path.extname(name).toLowerCase();
        if (ext === '.glb') return 0;
        if (ext === '.gltf') return 1;
        if (ext === '.spz') return 2;
        if (ext === '.ply') return 3;
        return 4;
      };
      candidates.sort((a, b) => rank(a.filename) - rank(b.filename));
      const dir = job.outputDir || this.cfg.outputDir;
      fs.mkdirSync(dir, { recursive: true });
      const base = (job.outputName || job.id).replace(/[<>:"/\\|?*\u0000-\u001f]/g, '_').replace(/[. ]+$/g, '') || job.id;
      const saved = [];
      for (const ref of candidates) {
        const query = new URLSearchParams({ filename: ref.filename, subfolder: ref.subfolder || '', type: ref.type || 'output' });
        const buffer = await this._buffer(`/view?${query.toString()}`, { timeoutMs: 180000 });
        if (buffer.length === 0) throw new Error(`下载到的 3D 输出为空：${ref.filename}`);
        const ext2 = path.extname(ref.filename).toLowerCase();
        let target;
        if (saved.length === 0) {
          target = this._outputPathFor(job, ext2);
        } else {
          target = path.join(dir, `${base}${ext2}`);
          let suffix = 2;
          while (fs.existsSync(target)) target = path.join(dir, `${base}-${suffix++}${ext2}`);
        }
        fs.writeFileSync(target, buffer, { flag: 'wx' });
        saved.push({ path: target, bytes: buffer.length, kind: ext2.replace('.', '') });
      }
      job.status = 'completed';
      job.outputPath = saved[0].path;
      job.outputFile = path.basename(saved[0].path);
      job.bytes = saved[0].bytes;
      job.outputFiles = saved;
      job.error = null;
      job.completedAt = new Date().toISOString();
      job.updatedAt = job.completedAt;
      this._persist();
      this.log('info', `工作流任务 ${job.id} 完成：${saved.map((f) => f.path).join(', ')}`);
      return;
    }
    let ref;
    if (kind === 'audio') ref = refs.find((r) => AUDIO_EXT.test(r.filename));
    else if (kind === 'video') ref = refs.find((r) => VIDEO_EXT.test(r.filename));
    else if (kind === 'image') ref = refs.find((r) => IMAGE_EXT.test(r.filename));
    if (!ref) ref = refs.find((r) => VIDEO_EXT.test(r.filename) || AUDIO_EXT.test(r.filename)) ?? refs[0];
    const query = new URLSearchParams({ filename: ref.filename, subfolder: ref.subfolder || '', type: ref.type || 'output' });
    const buffer = await this._buffer(`/view?${query.toString()}`, { timeoutMs: 180000 });
    if (buffer.length === 0) throw new Error('下载到的输出文件为空');
    const ext = (path.extname(ref.filename).toLowerCase() || (kind === 'audio' ? '.flac' : '.mp4'));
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
    this.log('info', `工作流任务 ${job.id} 完成：${target}（${buffer.length} bytes）`);
  }

  viewJob(job) {
    const end = job.completedAt ? Date.parse(job.completedAt) : (isTerminalStatus(job.status) ? Date.parse(job.updatedAt) : Date.now());
    const elapsed = Math.max(0, (end - Date.parse(job.createdAt)) / 1000);
    const promptText = job.prompt ?? '';
    return {
      job_id: job.id,
      status: job.status,
      template: job.template ?? job.preset ?? null,
      template_title: job.templateTitle ?? (STUDIO_TEMPLATES[job.template ?? job.preset]?.title) ?? job.modelTitle ?? null,
      output_kind: job.outputKind ?? 'video',
      output_path: job.outputPath ?? null,
      file_name: job.outputFile ?? null,
      bytes: job.bytes ?? null,
      model: job.model ?? 'ltx25',
      model_title: job.modelTitle ?? job.templateTitle ?? null,
      width: job.width ?? null,
      height: job.height ?? null,
      frames: job.frames ?? null,
      fps: job.fps ?? null,
      duration_seconds: job.frames && job.fps ? Math.round((job.frames / job.fps) * 100) / 100 : (job.duration ?? null),
      seed: job.seed ?? null,
      audio: Boolean(job.audio),
      steps: job.templateArgs?.steps ?? null,
      elapsed_seconds: Math.round(elapsed * 10) / 10,
      error: job.error ?? null,
      prompt_preview: promptText.length > 160 ? `${promptText.slice(0, 157)}...` : promptText,
      created_at: job.createdAt,
      ...(Array.isArray(job.outputFiles) && job.outputFiles.length > 0
        ? { output_files: job.outputFiles.map((f) => ({ path: f.path, bytes: f.bytes, kind: f.kind })) }
        : {}),
    };
  }

  studioCatalog() {
    const templates = STUDIO_TEMPLATE_IDS.map((id) => {
      const t = STUDIO_TEMPLATES[id];
      return {
        id,
        title: t.title,
        summary: t.summary,
        family: t.family,
        kind: t.kind ?? 'video',
        assets: t.assets ?? {},
        default_steps: t.defaultSteps ?? null,
        constraints: t.constraints ?? null,
      };
    });
    return {
      templates,
      notes: [
        'workflow 模板通过 comfy_video_workflow 调用；返回 queued/running 后用 comfy_video_wait 等待同一 job_id。',
        'width/height 在 H3/HyperFlow 系会向上取整到 32 的倍数；frames 遵守 17k+5（124–362）且 fps=24。',
        'enhance（SeedVR2/RIFE/RelayVSR）需要先上传输入视频；输出文件名默认使用 job_id。',
        '3D 模板（hunyuan3d_2_1 / pixal3d / trellis2 / triposplat / direct3d_v3）不走 prompt：图片模板用 image 参数；direct3d_v3 用 mesh + front_image；输出 GLB/SPZ（TripoSplat 同时有 SPZ 与网格 GLB 时 output_path 为 GLB，output_files 列出全部）。',
        '首个可用样片优先：hyperflow_t2v（快）、h3_i2v（质量）、h3_ref2v（参考一致性）。',
      ],
      output_dir: this.cfg.outputDir,
    };
  }
}

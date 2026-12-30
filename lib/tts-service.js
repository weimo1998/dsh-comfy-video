// Local TTS / ASR wrapper. Uses two isolated venvs and CLI scripts under
// tools/tts/. All GPU inference goes through the shared GpuLock.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { defaultPythonExe } from './paths.js';

function parseJsonLastLine(stdout) {
  const lines = String(stdout || '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    const line = lines[i];
    if (!line.startsWith('{')) continue;
    try { return JSON.parse(line); } catch { /* earlier line */ }
  }
  try { return JSON.parse(String(stdout || '').trim()); } catch { return null; }
}

function tail(text, max = 1600) {
  const s = String(text || '').trim();
  return s.length > max ? s.slice(-max) : s;
}

export class TtsService {
  constructor({ pluginDir, ttsPython, asrPython, ttsModelRoot, asrModelRoot, gpuLock = null, logger = null }) {
    this.pluginDir = path.resolve(pluginDir);
    this.ttsPython = ttsPython || process.env.DSH_TTS_PYTHON || defaultPythonExe();
    this.asrPython = asrPython || process.env.DSH_ASR_PYTHON || defaultPythonExe();
    this.ttsModelRoot = ttsModelRoot || process.env.DSH_TTS_MODEL_ROOT || '';
    this.asrModelRoot = asrModelRoot || process.env.DSH_ASR_MODEL_ROOT || '';
    this.gpuLock = gpuLock;
    this.logger = logger;
    this.tmpDir = path.join(os.tmpdir(), 'dsh-video-production');
  }

  log(level, message) {
    try {
      const fn = this.logger && typeof this.logger[level] === 'function' ? this.logger[level].bind(this.logger) : null;
      if (fn) fn(`[tts] ${message}`);
    } catch { /* ignore */ }
  }

  _run(exe, args, timeoutMs, extraEnv = {}) {
    return new Promise((resolve) => {
      let stdout = '';
      let stderr = '';
      let timedOut = false;
      const child = spawn(exe, args, { cwd: this.pluginDir, windowsHide: true, env: { ...process.env, ...extraEnv } });
      const timer = setTimeout(() => {
        timedOut = true;
        try { child.kill(); } catch { /* ignore */ }
      }, timeoutMs);
      child.stdout?.on('data', (d) => { stdout += d.toString(); });
      child.stderr?.on('data', (d) => { stderr += d.toString(); });
      child.on('error', (error) => { clearTimeout(timer); resolve({ code: -1, stdout, stderr: `${stderr}\n${error.message}`, timedOut }); });
      child.on('close', (code) => { clearTimeout(timer); resolve({ code: code ?? -1, stdout, stderr, timedOut }); });
    });
  }

  _ensureDir(file) {
    fs.mkdirSync(path.dirname(path.resolve(file)), { recursive: true });
  }

  async synth(args = {}) {
    const text = typeof args.text === 'string' ? args.text.trim() : '';
    if (!text) throw new Error('text 不能为空');
    if (typeof args.output !== 'string' || !args.output.trim()) throw new Error('output 必须是输出文件路径（wav/mp3）');
    const output = path.resolve(args.output);
    this._ensureDir(output);
    const engine = String(args.engine || 'voxcpm');
    if (!['voxcpm', 'dots', 'edge'].includes(engine)) throw new Error('engine 只能是 voxcpm / dots / edge');
    const script = path.join(this.pluginDir, 'tools', 'tts', 'tts_cli.py');
    if (!fs.existsSync(script)) return { ok: false, error: `TTS 适配器尚未就绪：缺少 ${script}` };
    const cli = [script, 'synth', '--engine', engine, '--text', text, '--out', output];
    const map = [
      ['language', '--language'], ['speaker_desc', '--speaker-desc'], ['ref_audio', '--ref-audio'],
      ['ref_text', '--ref-text'], ['instruct', '--instruct'], ['rate', '--rate'], ['voice', '--voice'], ['seed', '--seed'],
    ];
    for (const [key, flag] of map) {
      if (args[key] !== undefined && args[key] !== null && args[key] !== '') cli.push(flag, String(args[key]));
    }
    let locked = false;
    const lockLabel = 'tts:synth';
    if (this.gpuLock && engine !== 'edge') { await this.gpuLock.acquire(lockLabel, { waitMs: 1800000 }); locked = true; }
    try {
      const timeoutMs = args.timeout_seconds ? Math.min(3600000, Number(args.timeout_seconds) * 1000 + 120000) : 1200000;
      const result = await this._run(this.ttsPython, cli, timeoutMs,
        this.ttsModelRoot ? { DSH_TTS_MODEL_ROOT: this.ttsModelRoot } : {});
      const parsed = parseJsonLastLine(result.stdout);
      const ok = result.code === 0 && parsed && parsed.ok !== false;
      const out = { ok: Boolean(ok), engine, text_preview: text.slice(0, 80), ...(ok ? parsed : {}) };
      if (!ok) {
        out.error = parsed?.error || (result.timedOut ? 'TTS 超时' : `TTS CLI 退出码 ${result.code}`);
        out.stderr_tail = tail(result.stderr);
        out.stdout_tail = parsed ? undefined : tail(result.stdout);
      }
      this.log(ok ? 'info' : 'warn', `synth(${engine}) ${ok ? '完成' : '失败'}`);
      return out;
    } finally {
      if (locked) this.gpuLock.release(lockLabel);
    }
  }

  async asr(args = {}) {
    const action = String(args.action || 'subtitles');
    if (!['transcribe', 'subtitles'].includes(action)) throw new Error('action 只能是 transcribe 或 subtitles');
    if (typeof args.input !== 'string' || !args.input.trim()) throw new Error('input 必须是音视频文件路径');
    if (typeof args.output !== 'string' || !args.output.trim()) throw new Error('output 必须是输出文件路径（json 或 srt）');
    const input = path.resolve(args.input);
    const output = path.resolve(args.output);
    if (!fs.existsSync(input)) throw new Error(`找不到输入文件：${input}`);
    this._ensureDir(output);
    const script = path.join(this.pluginDir, 'tools', 'tts', 'asr_cli.py');
    if (!fs.existsSync(script)) return { ok: false, error: `ASR 适配器尚未就绪：缺少 ${script}` };
    const cli = [script, action, '--input', input, '--out', output];
    if (args.language) cli.push('--language', String(args.language));
    let tempScript = null;
    if (args.script) {
      const value = String(args.script);
      if (fs.existsSync(value) && fs.statSync(value).isFile()) {
        cli.push('--script', path.resolve(value));
      } else {
        fs.mkdirSync(this.tmpDir, { recursive: true });
        tempScript = path.join(this.tmpDir, `script-${Date.now()}.txt`);
        fs.writeFileSync(tempScript, value, 'utf8');
        cli.push('--script', tempScript);
      }
    }
    let locked = false;
    const lockLabel = 'asr';
    if (this.gpuLock) { await this.gpuLock.acquire(lockLabel, { waitMs: 1800000 }); locked = true; }
    try {
      const timeoutMs = args.timeout_seconds ? Math.min(3600000, Number(args.timeout_seconds) * 1000 + 120000) : 1200000;
      const result = await this._run(this.asrPython, cli, timeoutMs,
        this.asrModelRoot ? { DSH_ASR_MODEL_ROOT: this.asrModelRoot } : {});
      const parsed = parseJsonLastLine(result.stdout);
      const ok = result.code === 0 && parsed && parsed.ok !== false;
      const out = { ok: Boolean(ok), action, input, output, ...(ok ? parsed : {}) };
      if (!ok) {
        out.error = parsed?.error || (result.timedOut ? 'ASR 超时' : `ASR CLI 退出码 ${result.code}`);
        out.stderr_tail = tail(result.stderr);
        out.stdout_tail = parsed ? undefined : tail(result.stdout);
      }
      this.log(ok ? 'info' : 'warn', `asr(${action}) ${ok ? '完成' : '失败'}`);
      return out;
    } finally {
      if (tempScript) { try { fs.rmSync(tempScript, { force: true }); } catch { /* ignore */ } }
      if (locked) this.gpuLock.release(lockLabel);
    }
  }
}

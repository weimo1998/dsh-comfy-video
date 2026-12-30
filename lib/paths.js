// Portable default paths for the public dsh-comfy-video bundle.
// Every default can be overridden through plugin config or environment variables.

import os from 'node:os';
import path from 'node:path';

function envPath(name) {
  const value = process.env[name];
  if (typeof value !== 'string' || value.trim() === '') return null;
  return path.resolve(value.trim());
}

export function defaultComfyDir() {
  return envPath('DSH_COMFY_DIR')
    || (process.platform === 'win32' ? 'C:/ComfyUI' : path.join(os.homedir(), 'ComfyUI'));
}

export function defaultPythonExe() {
  const value = process.env.DSH_PYTHON || process.env.COMFYUI_PYTHON;
  if (typeof value === 'string' && value.trim() !== '') return value.trim();
  return process.platform === 'win32' ? 'python' : 'python3';
}

export function defaultOutputDir() {
  return envPath('DSH_VIDEO_OUTPUT_DIR')
    || path.join(os.homedir(), 'Videos', 'DSH-Video-Studio');
}

export function defaultProjectsRoot() {
  return envPath('DSH_VIDEO_PROJECTS_ROOT')
    || path.join(defaultOutputDir(), 'projects');
}

export function defaultGpuLockDir() {
  return envPath('DSH_GPU_LOCK_DIR')
    || envPath('VIDEO_GPU_LOCK')
    || path.join(os.tmpdir(), 'dsh-video-production-gpu.lock');
}

// A bare executable name (for example "python") must stay bare so the OS can
// resolve it through PATH; only explicit paths are normalised with path.resolve.
export function normalizeExecutable(value, fallback) {
  const raw = String(value ?? '').trim() || fallback;
  if (raw.includes('/') || raw.includes('\\')) return path.resolve(raw);
  return raw;
}

// Cross-process GPU lock. Only one heavy GPU task (ComfyUI generate/upscale,
// Blender/UE/C4D render, Premiere/AE export, TTS inference) may run at a time.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export class GpuLock {
  constructor(dir) {
    if (!dir) throw new Error('GpuLock 需要目录路径');
    this.dir = path.resolve(dir);
    this.ownerFile = path.join(this.dir, 'owner.json');
  }

  readOwner() {
    try {
      return JSON.parse(fs.readFileSync(this.ownerFile, 'utf8'));
    } catch {
      return null;
    }
  }

  _isStale(owner, staleMs) {
    if (!owner) {
      try {
        return Date.now() - fs.statSync(this.dir).mtimeMs > 120000;
      } catch {
        return false;
      }
    }
    if (owner.host === os.hostname() && Number.isInteger(owner.pid)) {
      try {
        process.kill(owner.pid, 0);
        return false;
      } catch (error) {
        return error?.code !== 'EPERM';
      }
    }
    return !(typeof owner.acquiredTs === 'number' && Date.now() - owner.acquiredTs < staleMs);
  }

  async acquire(label, { waitMs = 600000, staleMs = 3600000 } = {}) {
    const deadline = Date.now() + Math.max(0, waitMs);
    for (;;) {
      try {
        fs.mkdirSync(this.dir);
        fs.writeFileSync(this.ownerFile, JSON.stringify({
          label,
          host: os.hostname(),
          pid: process.pid,
          acquiredAt: new Date().toISOString(),
          acquiredTs: Date.now(),
        }), 'utf8');
        return { label, dir: this.dir };
      } catch (error) {
        if (error?.code !== 'EEXIST') throw error;
        const owner = this.readOwner();
        if (this._isStale(owner, staleMs)) {
          try {
            fs.rmSync(this.dir, { recursive: true, force: true });
          } catch { /* another waiter may have removed it */ }
          continue;
        }
        if (Date.now() >= deadline) {
          const busy = new Error(`GPU 正被占用：${owner?.label ?? 'unknown'}（${owner?.acquiredAt ?? '未知时间'}）。稍后重试，或等待占用的任务结束。`);
          busy.busy = true;
          busy.owner = owner;
          throw busy;
        }
        await sleep(3000);
      }
    }
  }

  release(label) {
    const owner = this.readOwner();
    if (label && owner && owner.label && owner.label !== label) {
      // Someone else acquired the lock (for example after a stale/forced clear).
      // Never release a lock we no longer own.
      return false;
    }
    try {
      fs.rmSync(this.dir, { recursive: true, force: true });
      return true;
    } catch (error) {
      if (error?.code === 'ENOENT') return true;
      return false;
    }
  }

  status() {
    let held = false;
    try {
      held = fs.existsSync(this.dir);
    } catch {
      held = false;
    }
    const owner = this.readOwner();
    return { held, owner, dir: this.dir };
  }
}
